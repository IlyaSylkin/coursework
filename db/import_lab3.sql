-- Запускается в отдельной копии БД ЛР 3 после её setup.sql.
\set ON_ERROR_STOP on
BEGIN;

DO $$
BEGIN
    IF to_regclass('public.schema_migrations') IS NOT NULL
       OR to_regclass('public.order_items') IS NULL OR to_regclass('public.refunds') IS NULL THEN
        RAISE EXCEPTION 'Для переноса требуется отдельная база в состоянии ЛР 3';
    END IF;
END $$;

ALTER SCHEMA public RENAME TO lab3_source;
REVOKE ALL ON SCHEMA lab3_source FROM PUBLIC;
CREATE SCHEMA public;
SET LOCAL search_path TO public, pg_catalog;

\set migration_transaction on
\ir setup.sql
\unset migration_transaction

ALTER TABLE events DISABLE TRIGGER audit_events;
ALTER TABLE orders DISABLE TRIGGER audit_orders;
ALTER TABLE tickets DISABLE TRIGGER ticket_issue_after_payment;

INSERT INTO users (id, first_name, last_name, email) OVERRIDING SYSTEM VALUE
SELECT id, first_name, last_name, lower(email) FROM lab3_source.users;
INSERT INTO organizers OVERRIDING SYSTEM VALUE SELECT * FROM lab3_source.organizers;
INSERT INTO organizer_members SELECT * FROM lab3_source.organizer_members;
INSERT INTO venues OVERRIDING SYSTEM VALUE SELECT * FROM lab3_source.venues;
INSERT INTO venue_zones OVERRIDING SYSTEM VALUE SELECT * FROM lab3_source.venue_zones;
INSERT INTO seats OVERRIDING SYSTEM VALUE SELECT * FROM lab3_source.seats;
INSERT INTO artists OVERRIDING SYSTEM VALUE SELECT * FROM lab3_source.artists;
INSERT INTO events (id, venue_id, name, description, status, sales_start, sales_end, starts_at, ends_at)
OVERRIDING SYSTEM VALUE
SELECT id, venue_id, name, description, 'draft', sales_start, sales_end, starts_at, ends_at
FROM lab3_source.events;
INSERT INTO event_organizers SELECT * FROM lab3_source.event_organizers;
INSERT INTO event_artists SELECT * FROM lab3_source.event_artists;
INSERT INTO promo_codes (id, code, discount_type, discount_value, valid_from, valid_to) OVERRIDING SYSTEM VALUE
SELECT id, upper(code), discount_type, discount_value, valid_from, valid_to FROM lab3_source.promo_codes;

INSERT INTO event_zones (event_id, name, price)
SELECT ez.event_id, vz.name, ez.price FROM lab3_source.event_zones ez
JOIN lab3_source.venue_zones vz ON vz.id = ez.zone_id
WHERE ez.price > 0 ORDER BY ez.event_id, ez.zone_id;

INSERT INTO event_seats (event_zone_id, row_no, seat_no)
SELECT new.id, s.row_no, s.seat_no
FROM lab3_source.event_zones old
JOIN lab3_source.venue_zones vz ON vz.id = old.zone_id
JOIN lab3_source.seats s ON s.zone_id = vz.id
JOIN event_zones new ON new.event_id = old.event_id AND new.name = vz.name
ORDER BY new.id, s.row_no, s.seat_no;

UPDATE events new SET status = old.status FROM lab3_source.events old WHERE old.id = new.id;

CREATE TEMP TABLE billable_items ON COMMIT DROP AS
SELECT * FROM lab3_source.order_items WHERE order_id IS NOT NULL AND price - discount > 0;

INSERT INTO orders (id, user_id, promo_code_id, contact_phone, contact_email, status, created_at, held_until)
OVERRIDING SYSTEM VALUE
SELECT o.id, o.user_id, o.promo_code_id, o.contact_phone, o.contact_email, o.status, o.created_at, o.held_until
FROM lab3_source.orders o
WHERE EXISTS (SELECT FROM billable_items i WHERE i.order_id = o.id)
   OR NOT EXISTS (SELECT FROM lab3_source.order_items i WHERE i.order_id = o.id);

INSERT INTO order_items (id, order_id, event_seat_id, holder_first_name, holder_last_name, price, discount, status)
OVERRIDING SYSTEM VALUE
SELECT i.id, i.order_id, s.id, i.holder_first_name, i.holder_last_name, i.price, i.discount, i.status
FROM billable_items i
JOIN lab3_source.seats original ON original.id = i.seat_id
JOIN lab3_source.venue_zones vz ON vz.id = i.zone_id
JOIN event_zones z ON z.event_id = i.event_id AND z.name = vz.name
JOIN event_seats s ON s.event_zone_id = z.id AND s.row_no IS NOT DISTINCT FROM original.row_no
    AND s.seat_no = original.seat_no;

INSERT INTO payments (id, order_id, provider_txn_id, status, amount, created_at, captured_at, authorization_key, provider) OVERRIDING SYSTEM VALUE
SELECT p.id, p.order_id, p.provider_txn_id, p.status, p.amount, p.created_at, p.captured_at, NULL, 'legacy'
FROM lab3_source.payments p JOIN orders o ON o.id = p.order_id;

INSERT INTO tickets (id, access_code, status)
SELECT t.id, t.access_code, CASE WHEN t.status = 'refunded' THEN 'void' ELSE t.status END
FROM lab3_source.tickets t JOIN order_items i ON i.id = t.id;

INSERT INTO refunds (id, order_item_id, payment_id, order_id, requested_at, completed_at, rate, amount, status, reason)
OVERRIDING SYSTEM VALUE
SELECT r.id, r.ticket_id, r.payment_id, r.order_id, r.requested_at, r.completed_at, r.rate, r.amount,
       CASE WHEN r.status = 'sent' THEN 'pending' ELSE r.status END,
       CASE WHEN e.status = 'cancelled' THEN 'event_cancelled' ELSE 'customer_request' END
FROM lab3_source.refunds r JOIN order_items i ON i.id = r.ticket_id
JOIN v_order_item_locations loc ON loc.order_item_id = i.id JOIN events e ON e.id = loc.event_id
WHERE r.amount > 0;

INSERT INTO refund_attempts (refund_id, status, failure_reason)
SELECT r.id, 'review', 'В ЛР 3 внешний ID отправленного возврата не сохранялся'
FROM refunds r JOIN lab3_source.refunds original ON original.id = r.id WHERE original.status = 'sent';

SET CONSTRAINTS ALL IMMEDIATE;
ALTER TABLE events ENABLE TRIGGER audit_events;
ALTER TABLE orders ENABLE TRIGGER audit_orders;
ALTER TABLE tickets ENABLE TRIGGER ticket_issue_after_payment;

DO $$
DECLARE
    table_name text;
    last_id integer;
BEGIN
    FOREACH table_name IN ARRAY ARRAY[
        'users', 'organizers', 'venues', 'venue_zones', 'seats', 'artists', 'events', 'promo_codes',
        'orders', 'order_items', 'payments', 'refunds'
    ] LOOP
        EXECUTE format('SELECT max(id) FROM public.%I', table_name) INTO last_id;
        PERFORM setval(pg_get_serial_sequence(format('public.%I', table_name), 'id'), coalesce(last_id, 1), last_id IS NOT NULL);
    END LOOP;

    IF (SELECT count(*) FROM order_items) <> (SELECT count(*) FROM billable_items)
       OR EXISTS (
           SELECT 1 FROM lab3_source.tickets original JOIN billable_items i ON i.id = original.id
           LEFT JOIN tickets copied ON copied.id = original.id
           WHERE copied.access_code IS DISTINCT FROM original.access_code
       ) OR EXISTS (
           SELECT 1 FROM lab3_source.payments original LEFT JOIN payments copied ON copied.id = original.id
           WHERE copied.amount IS DISTINCT FROM original.amount
       ) OR EXISTS (
           SELECT 1 FROM lab3_source.refunds original LEFT JOIN refunds copied ON copied.id = original.id
           WHERE original.amount > 0 AND copied.amount IS DISTINCT FROM original.amount
       ) THEN
        RAISE EXCEPTION 'Не удалось сохранить позиции, коды билетов или суммы ЛР 3';
    END IF;
END $$;

REFRESH MATERIALIZED VIEW mv_monthly_revenue;

SELECT
    (SELECT count(*) FROM orders) AS orders_imported,
    (SELECT count(*) FROM order_items) AS positions_imported,
    (SELECT count(*) FROM tickets) AS tickets_imported,
    (SELECT count(*) FROM lab3_source.tickets t WHERE NOT EXISTS (SELECT FROM tickets new WHERE new.id = t.id)) AS free_tickets_excluded,
    (SELECT count(*) FROM payments) AS payments_imported,
    (SELECT count(*) FROM refunds) AS refunds_imported;
COMMIT;

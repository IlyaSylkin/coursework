-- Профили: events_count=15 для демонстрации, events_count=320 для EXPLAIN.
-- Запускается владельцем в отдельной пустой БД курсовой.
\set ON_ERROR_STOP on
\if :{?events_count}
\else
    \set events_count 15
\endif
BEGIN;
SET LOCAL TIME ZONE 'Europe/Moscow';
CREATE TEMP TABLE seed_parameters ON COMMIT DROP AS
SELECT :events_count::integer AS events_count, statement_timestamp() AS anchor;

DO $$
BEGIN
    IF EXISTS (SELECT FROM users) OR EXISTS (SELECT FROM events) THEN
        RAISE EXCEPTION 'Генератор запускается в пустой учебной базе';
    END IF;
    IF (SELECT events_count FROM seed_parameters) NOT BETWEEN 10 AND 2000 THEN
        RAISE EXCEPTION 'events_count должен лежать в диапазоне 10–2000';
    END IF;
END $$;

INSERT INTO users (first_name, last_name, email) VALUES ('Вера', 'Павлова', 'fixture-organizer@example.test');
INSERT INTO organizers (name, inn) VALUES ('Объединение «Городская сцена»', '7709876543');
INSERT INTO organizer_members (organizer_id, user_id)
SELECT o.id, u.id FROM organizers o CROSS JOIN users u;
INSERT INTO users (first_name, last_name, email)
SELECT (ARRAY['Иван','Софья','Пётр','Нина','Олег','Анна'])[1 + id % 6],
       (ARRAY['Романов','Исаева','Соколов','Орлова','Егоров','Попова'])[1 + id % 6],
       'fixture-buyer-' || id || '@example.test'
FROM seed_parameters, generate_series(1, greatest(35, events_count * 14)) AS id;
CREATE TEMP TABLE seed_buyers ON COMMIT DROP AS
SELECT id, first_name, last_name, row_number() OVER (ORDER BY id)::int AS seq
FROM users WHERE email LIKE 'fixture-buyer-%';
CREATE INDEX ON seed_buyers (seq);

INSERT INTO venues (name, city, latitude, longitude) VALUES
    ('Сцена на Набережной', 'Москва', 55.74, 37.61), ('Городская филармония', 'Москва', 55.75, 37.62);

CREATE TEMP TABLE seed_event_dates ON COMMIT DROP AS
SELECT n, (date_trunc('day', anchor) + (n - events_count + greatest(3, events_count / 7)) * interval '1 day'
           + interval '19 hours') AS starts, anchor
FROM seed_parameters, generate_series(1, events_count) AS n;
INSERT INTO events (venue_id, name, sales_start, sales_end, starts_at, ends_at)
SELECT (SELECT id FROM venues ORDER BY id OFFSET n % 2 LIMIT 1),
       (ARRAY['Камерный концерт','Вечер джаза','Оркестр','Авторская программа'])[1 + n % 4] || ' №' || n,
       starts - interval '60 days', starts, starts, starts + interval '2 hours'
FROM seed_event_dates ORDER BY n;
INSERT INTO event_organizers (event_id, organizer_id)
SELECT e.id, o.id FROM events e CROSS JOIN organizers o;

INSERT INTO event_zones (event_id, name, price)
SELECT e.id, zone, price FROM events e CROSS JOIN
    (VALUES ('Партер', 2000), ('Балкон', 1250), ('Амфитеатр', 1600)) zones(zone, price);
INSERT INTO event_seats (event_zone_id, row_no, seat_no)
SELECT z.id, r.row_no, s.seat_no FROM event_zones z
CROSS JOIN generate_series(1, 5) r(row_no) CROSS JOIN generate_series(1, 16) s(seat_no);

INSERT INTO promo_codes (code, discount_type, discount_value, valid_from, valid_to) VALUES
    ('FIX100', 'fixed', 100, current_date - 365, current_date + 365),
    ('WELCOME10', 'percent', 10, current_date - 365, current_date + 365);

UPDATE events e SET status = CASE WHEN d.n = 7 OR d.n % 31 = 0 THEN 'cancelled'
            WHEN d.starts < d.anchor THEN 'completed'
            WHEN d.n % 23 = 0 THEN 'draft' ELSE 'published' END
FROM seed_event_dates d WHERE e.starts_at = d.starts;

INSERT INTO event_cancellations (event_id, reason, created_at, processed_at)
SELECT id, 'Отмена по решению организатора', least(starts_at - interval '5 days', now() - interval '2 hours'),
       least(starts_at - interval '5 days', now() - interval '1 hour')
FROM events WHERE status = 'cancelled';


CREATE TEMP TABLE seed_positions ON COMMIT DROP AS
SELECT s.id AS seat_id, e.id AS event_id, z.price, e.starts_at,
       u.id AS user_id, u.first_name, u.last_name,
       CASE WHEN e.status = 'published' AND s.id % 17 = 0 THEN 'held'
            WHEN s.id % 13 = 0 THEN 'expired'
            WHEN s.id % 23 = 0 THEN 'cancelled' ELSE 'paid' END AS order_status,
       CASE WHEN e.status = 'published' AND s.id % 17 = 0 THEN p.anchor - interval '5 minutes'
            ELSE least(e.starts_at - interval '20 days', p.anchor - interval '1 day')
                 - (s.id % 400) * interval '1 hour' END AS created_at
FROM event_seats s JOIN event_zones z ON z.id = s.event_zone_id JOIN events e ON e.id = z.event_id
CROSS JOIN seed_parameters p
JOIN seed_buyers u ON u.seq = 1 + (s.id * 31 + s.id / 11) % greatest(35, p.events_count * 14)
WHERE e.status <> 'draft'
  AND s.seat_no <= CASE WHEN e.status = 'published' AND e.id % 5 = 0 THEN 2 ELSE 9 + (e.id % 4) END;
CREATE INDEX ON seed_positions (seat_id);

INSERT INTO orders (user_id, promo_code_id, contact_email, status, created_at, held_until)
SELECT user_id,
       CASE WHEN seat_id % 9 = 0 THEN (SELECT id FROM promo_codes WHERE code = 'FIX100') END,
       'fixture-seat-' || seat_id || '@example.test', order_status, created_at, created_at + interval '15 minutes'
FROM seed_positions ORDER BY seat_id;
INSERT INTO order_items (order_id, event_seat_id, holder_first_name, holder_last_name, price, discount, status)
SELECT o.id, s.seat_id, s.first_name, s.last_name, s.price,
       CASE WHEN s.seat_id % 9 = 0 THEN 100 ELSE 0 END,
       CASE WHEN s.order_status = 'paid' THEN 'sold' ELSE s.order_status END
FROM orders o JOIN seed_positions s ON s.seat_id = split_part(split_part(o.contact_email, '@', 1), '-', 3)::integer;

INSERT INTO payments (order_id, provider_txn_id, status, amount, created_at, captured_at, authorization_key)
SELECT o.id, 'fixture-payment-' || o.id, 'captured', i.price - i.discount, o.created_at + interval '2 minutes',
       o.created_at + interval '3 minutes', NULL
FROM orders o JOIN order_items i ON i.order_id = o.id WHERE o.status = 'paid';
INSERT INTO payments (order_id, provider_txn_id, status, amount, created_at, authorization_key)
SELECT o.id, 'fixture-declined-' || o.id, 'declined', i.price - i.discount, o.created_at + interval '1 minute', NULL
FROM orders o JOIN order_items i ON i.order_id = o.id WHERE o.status = 'paid' AND o.id % 29 = 0;
INSERT INTO tickets (id) SELECT id FROM order_items WHERE status = 'sold';

CREATE TEMP TABLE seed_returns ON COMMIT DROP AS
WITH selected AS (
    SELECT i.id AS item_id, i.order_id, p.id AS payment_id, i.price - i.discount AS paid,
           e.status AS event_status, e.starts_at,
           least(e.starts_at - interval '8 days', sp.anchor - interval '1 hour') AS requested_at,
           i.id % 71 <> 0 AS finished
    FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
    JOIN events e ON e.id = loc.event_id JOIN payments p ON p.order_id = i.order_id AND p.status = 'captured'
    CROSS JOIN seed_parameters sp
    WHERE e.status = 'cancelled' OR i.id % 11 = 0
), rated AS (
    SELECT *, CASE WHEN event_status = 'cancelled' OR starts_at - requested_at >= interval '240 hours'
                   THEN 100 ELSE 50 END AS rate
    FROM selected
)
SELECT *, CASE WHEN event_status = 'cancelled' THEN 'event_cancelled' ELSE 'customer_request' END AS reason
FROM rated;
UPDATE order_items i SET status = 'returned' FROM seed_returns r WHERE i.id = r.item_id;
UPDATE tickets t SET status = 'void' FROM seed_returns r WHERE t.id = r.item_id;
INSERT INTO refunds (order_item_id, payment_id, order_id, rate, amount, requested_at, completed_at, status, reason)
SELECT item_id, payment_id, order_id, rate, round(paid * rate / 100, 2), requested_at,
       CASE WHEN finished THEN requested_at + interval '30 minutes' END,
       CASE WHEN finished THEN 'done' ELSE 'pending' END, reason
FROM seed_returns;

INSERT INTO refund_attempts (refund_id, provider_refund_id, status, created_at, first_sent_at, last_sent_at, send_count)
SELECT r.id, 'fixture-ref-' || r.id,
       CASE WHEN r.status = 'done' THEN 'succeeded' ELSE 'sent' END,
       r.requested_at, r.requested_at + interval '1 minute', r.requested_at + interval '1 minute', 1
FROM refunds r
WHERE r.status = 'done' OR r.id % 2 = 0;

-- Несколько мультипозиционных оплаченных заказов (по 2 места) и один заказ в процессе оплаты (paying).
DO $$
DECLARE
    pub_event integer;
    buyer record;
    pair record;
    ord_id integer;
    pay_seat integer;
    pay_price numeric;
    ts timestamptz;
BEGIN
    SELECT id INTO pub_event FROM events WHERE status = 'published' ORDER BY id LIMIT 1;
    SELECT id, first_name, last_name, email INTO buyer FROM users WHERE email LIKE 'fixture-buyer-%' ORDER BY id LIMIT 1;
    SELECT anchor - interval '10 minutes' INTO ts FROM seed_parameters;
    IF pub_event IS NOT NULL AND buyer.id IS NOT NULL THEN
        FOR pair IN
            SELECT s1.id AS seat1, s2.id AS seat2, z.price
            FROM event_zones z
            JOIN event_seats s1 ON s1.event_zone_id = z.id AND s1.seat_no = 15
            JOIN event_seats s2 ON s2.event_zone_id = z.id AND s2.seat_no = 16 AND s2.row_no = s1.row_no
            WHERE z.event_id = pub_event
              AND NOT EXISTS (SELECT 1 FROM order_items i WHERE i.event_seat_id IN (s1.id, s2.id) AND i.status IN ('held', 'sold'))
            ORDER BY z.id, s1.row_no LIMIT 5
        LOOP
            INSERT INTO orders (user_id, contact_email, status, created_at, held_until)
            VALUES (buyer.id, buyer.email, 'paid', ts - interval '1 day', ts - interval '1 day' + interval '15 minutes')
            RETURNING id INTO ord_id;
            INSERT INTO order_items (order_id, event_seat_id, holder_first_name, holder_last_name, price, discount, status)
            VALUES (ord_id, pair.seat1, buyer.first_name, buyer.last_name, pair.price, 0, 'sold'),
                   (ord_id, pair.seat2, buyer.first_name, buyer.last_name, pair.price, 0, 'sold');
            INSERT INTO payments (order_id, provider_txn_id, status, amount, created_at, captured_at, authorization_key)
            VALUES (ord_id, 'fixture-multi-' || ord_id, 'captured', pair.price * 2,
                    ts - interval '1 day' + interval '1 minute', ts - interval '1 day' + interval '2 minutes', NULL);
            INSERT INTO tickets (id) SELECT id FROM order_items WHERE order_id = ord_id;
        END LOOP;

        SELECT s.id, z.price INTO pay_seat, pay_price
        FROM event_zones z JOIN event_seats s ON s.event_zone_id = z.id
        WHERE z.event_id = pub_event AND s.seat_no = 14
          AND NOT EXISTS (SELECT 1 FROM order_items i WHERE i.event_seat_id = s.id AND i.status IN ('held', 'sold'))
        ORDER BY z.id, s.row_no LIMIT 1;
        IF pay_seat IS NOT NULL THEN
            INSERT INTO orders (user_id, contact_email, status, created_at, held_until)
            VALUES (buyer.id, buyer.email, 'paying', ts, ts + interval '15 minutes')
            RETURNING id INTO ord_id;
            INSERT INTO order_items (order_id, event_seat_id, holder_first_name, holder_last_name, price, discount, status)
            VALUES (ord_id, pay_seat, buyer.first_name, buyer.last_name, pay_price, 0, 'held');
            INSERT INTO payments (order_id, provider_txn_id, status, amount, created_at, authorization_key)
            VALUES (ord_id, 'fixture-paying-' || ord_id, 'accepted', pay_price, ts + interval '1 minute', NULL);
        END IF;
    END IF;
END $$;

COMMIT;
ANALYZE;
\ir refresh_analytics.sql

SELECT (SELECT count(*) FROM events) AS events, (SELECT count(*) FROM event_seats) AS seats,
       (SELECT count(*) FROM orders) AS orders, (SELECT count(*) FROM order_items) AS items,
       (SELECT count(*) FROM tickets) AS tickets, (SELECT count(*) FROM payments) AS payments,
       (SELECT count(*) FROM refunds) AS refunds;

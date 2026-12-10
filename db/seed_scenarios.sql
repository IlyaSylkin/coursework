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

UPDATE events e SET status = CASE WHEN d.n % 31 = 0 THEN 'cancelled'
            WHEN d.starts < d.anchor THEN 'completed'
            WHEN d.n % 23 = 0 THEN 'draft' ELSE 'published' END
FROM seed_event_dates d WHERE e.starts_at = d.starts;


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
WHERE e.status <> 'draft' AND s.seat_no <= 9 + (e.id % 4);
CREATE INDEX ON seed_positions (seat_id);

INSERT INTO orders (user_id, contact_email, status, created_at, held_until)
SELECT user_id, 'fixture-seat-' || seat_id || '@example.test', order_status, created_at, created_at + interval '15 minutes'
FROM seed_positions ORDER BY seat_id;
INSERT INTO order_items (order_id, event_seat_id, holder_first_name, holder_last_name, price, discount, status)
SELECT o.id, s.seat_id, s.first_name, s.last_name, s.price,
       CASE WHEN s.seat_id % 9 = 0 THEN 100 ELSE 0 END,
       CASE WHEN s.order_status = 'paid' THEN 'sold' ELSE s.order_status END
FROM orders o JOIN seed_positions s ON s.seat_id = split_part(split_part(o.contact_email, '@', 1), '-', 3)::integer;

INSERT INTO payments (order_id, provider_txn_id, status, amount, created_at, captured_at, provider, authorization_key)
SELECT o.id, 'fixture-payment-' || o.id, 'captured', i.price - i.discount, o.created_at + interval '2 minutes',
       o.created_at + interval '3 minutes', 'legacy', NULL
FROM orders o JOIN order_items i ON i.order_id = o.id WHERE o.status = 'paid';
INSERT INTO payments (order_id, provider_txn_id, status, amount, created_at, provider, authorization_key)
SELECT o.id, 'fixture-declined-' || o.id, 'declined', i.price - i.discount, o.created_at + interval '1 minute', 'legacy', NULL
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

COMMIT;
ANALYZE;
\ir refresh_analytics.sql

SELECT (SELECT count(*) FROM events) AS events, (SELECT count(*) FROM event_seats) AS seats,
       (SELECT count(*) FROM orders) AS orders, (SELECT count(*) FROM order_items) AS items,
       (SELECT count(*) FROM tickets) AS tickets, (SELECT count(*) FROM payments) AS payments,
       (SELECT count(*) FROM refunds) AS refunds;

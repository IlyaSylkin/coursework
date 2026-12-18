#!/usr/bin/env bash
# Проверка обновления схемы с возвратами в одноразовом PostgreSQL.
set -euo pipefail
cd "$(dirname "$0")/.."
container=$(docker run --rm -d --network none -e POSTGRES_HOST_AUTH_METHOD=trust \
    -v "$PWD/db:/database:ro" postgres:17)
trap 'docker stop --timeout 2 "$container" >/dev/null' EXIT
for _ in {1..60}; do
    if docker exec "$container" pg_isready -h 127.0.0.1 -U postgres >/dev/null; then break; fi
    sleep 1
done

run_sql() {
    docker exec -i "$container" psql -X -q -v ON_ERROR_STOP=1 -U postgres -d "$@"
}

docker exec "$container" createdb -U postgres refund_upgrade
run_sql refund_upgrade -f /database/migrations/001_initial.sql -f /database/migrations/002_booking.sql
run_sql refund_upgrade <<'SQL'
-- До версии 003 на позицию можно оформить только один возврат.
INSERT INTO venues (name, city, latitude, longitude) VALUES ('Зал', 'Москва', 55, 37);
INSERT INTO events (venue_id, name, sales_start, sales_end, starts_at, ends_at)
VALUES (1, 'Джаз', now() - interval '1 day', now() + interval '7 days',
        now() + interval '8 days', now() + interval '9 days');
INSERT INTO event_zones (event_id, name, price) VALUES (1, 'Партер', 100);
INSERT INTO event_seats (event_zone_id, row_no, seat_no) VALUES (1, 1, 1);
INSERT INTO orders (contact_phone, status, held_until) VALUES ('123', 'paid', now() + interval '15 minutes');
INSERT INTO order_items (order_id, event_seat_id, holder_first_name, holder_last_name, price, status)
VALUES (1, 1, 'Иван', 'Иванов', 100, 'returned');
INSERT INTO payments (order_id, provider_txn_id, status, amount, captured_at)
VALUES (1, 'demo', 'captured', 100, now());
INSERT INTO refunds (order_item_id, payment_id, order_id, rate, amount, status, completed_at)
VALUES (1, 1, 1, 50, 50, 'done', now());
SELECT id, order_item_id, amount, status FROM refunds;

\i /database/setup.sql
UPDATE events SET status = 'cancelled' WHERE id = 1;
SELECT register_refund(1, 1, 'event_cancelled', 100, 50);
\i /database/setup.sql
SELECT id, order_item_id, amount, status, reason FROM refunds ORDER BY id;
DO $$
BEGIN
    ASSERT (SELECT array_agg(version ORDER BY version) FROM schema_migrations) = ARRAY[1,2,3,4,5,6,7,8,9,10];
    ASSERT to_regprocedure('public.guard_event_layout()') IS NOT NULL;
    ASSERT (SELECT count(*) FROM pg_views WHERE schemaname = 'public' AND viewname LIKE 'report_%') = 8;
    ASSERT (SELECT count(*) FROM payments) = 1;
    ASSERT NOT EXISTS (SELECT FROM payment_operations WHERE status = 'pending');
    ASSERT EXISTS (SELECT FROM payments WHERE id = 1 AND order_id = 1 AND status = 'succeeded' AND amount = 100);
    ASSERT (SELECT count(*) FROM refunds) = 2;
    ASSERT EXISTS (SELECT FROM refunds WHERE id = 1 AND order_item_id = 1 AND payment_id = 1
                   AND reason = 'customer_request' AND amount = 50 AND status = 'done');
    ASSERT EXISTS (SELECT FROM refunds WHERE order_item_id = 1 AND payment_id = 1
                   AND reason = 'event_cancelled' AND amount = 50 AND status = 'pending');
END $$;
SQL

# Обновление с 006 при уже поставленных командах. Сверяем все исходные атрибуты.
docker exec "$container" createdb -U postgres payment_upgrade
for script in db/migrations/00[1-6]_*.sql; do
    run_sql payment_upgrade -f "/database/migrations/${script##*/}"
done
run_sql payment_upgrade <<'SQL'
INSERT INTO orders (contact_phone, held_until)
SELECT n::text, now() + interval '15 minutes' FROM generate_series(1, 4) AS n;
INSERT INTO payments (order_id, provider_txn_id, status, amount, capture_key, capture_requested_at)
VALUES (1, 'emulator-a', 'created', 100, NULL, NULL),
       (2, 'emulator-b', 'accepted', 200, gen_random_uuid(), now()),
       (3, 'emulator-c', 'voiding', 300, NULL, NULL);
INSERT INTO payments (order_id, provider_txn_id, status, amount, authorization_key)
VALUES (4, 'fixture-paying', 'accepted', 400, NULL);
CREATE TEMP TABLE saved AS
SELECT id, order_id, provider_txn_id,
       CASE WHEN status IN ('accepted', 'voiding') THEN 'waiting_for_capture' ELSE status END AS status,
       amount, created_at, captured_at FROM payments;
CREATE TEMP TABLE keys AS
SELECT id, authorization_key, capture_key, capture_requested_at FROM payments;
\i /database/setup.sql
\i /database/setup.sql
DO $$
BEGIN
    CREATE TEMP TABLE actual AS
    SELECT id, order_id, provider_txn_id, status, amount, created_at, captured_at FROM payments;
    ASSERT NOT EXISTS ((TABLE actual EXCEPT TABLE saved) UNION ALL (TABLE saved EXCEPT TABLE actual));
    ASSERT (SELECT array_agg(action ORDER BY payment_id) FROM payment_operations WHERE status = 'pending')
        = ARRAY['create', 'capture', 'cancel'];
    ASSERT (SELECT bool_and(send_count = 0 AND first_sent_at = created_at AND last_sent_at IS NULL)
            FROM payment_operations WHERE status = 'pending');
    ASSERT (SELECT bool_and(op.idempotency_key = CASE WHEN action = 'capture' THEN k.capture_key
                                                     ELSE k.authorization_key END)
            FROM payment_operations op JOIN keys k ON k.id = op.payment_id);
    ASSERT (SELECT op.created_at = k.capture_requested_at FROM payment_operations op
            JOIN keys k ON k.id = op.payment_id WHERE op.payment_id = 2 AND action = 'capture');
    ASSERT NOT EXISTS (SELECT FROM payment_operations WHERE payment_id = 4);
END $$;
SQL

# В 007 уже есть отправленные запросы. Повтор после обновления должен сохранить
# их ключи, счётчики, расписание и прежнюю границу в 24 часа.
docker exec "$container" createdb -U postgres operation_upgrade
for script in db/migrations/00[1-7]_*.sql; do
    run_sql operation_upgrade -f "/database/migrations/${script##*/}"
done
run_sql operation_upgrade <<'SQL'
INSERT INTO orders (contact_phone, held_until)
SELECT n::text, now() + interval '15 minutes' FROM generate_series(1, 4) AS n;
INSERT INTO payments (order_id, provider_txn_id, status, amount)
SELECT id, 'emulator-' || id, 'created', 100 FROM orders ORDER BY id;
UPDATE payments SET status = 'accepted', capture_key = gen_random_uuid(),
    capture_requested_at = now() WHERE id IN (1, 3);
UPDATE payments SET status = 'voiding' WHERE id = 2;
UPDATE payment_operations SET first_sent_at = now(), last_sent_at = now(), send_count = 2,
    retry_until = now() + interval '24 hours', next_action_at = now() + interval '1 minute'
WHERE status = 'pending' AND payment_id <> 4;
UPDATE payments SET status = 'captured', captured_at = now() WHERE id = 3;
CREATE TEMP TABLE expected AS
SELECT op.payment_id, CASE op.action WHEN 'authorize' THEN 'create' WHEN 'void' THEN 'cancel' ELSE op.action END,
       op.status, op.send_count, op.first_sent_at, op.last_sent_at,
       op.next_action_at, op.failure_reason, op.retry_until,
       CASE WHEN op.action = 'capture' THEN p.capture_key ELSE p.authorization_key END AS idempotency_key
FROM payment_operations op JOIN payments p ON p.id = op.payment_id;
\i /database/setup.sql
CREATE TEMP TABLE migrated AS TABLE payment_operations;
\i /database/setup.sql
DO $$
BEGIN
    ASSERT NOT EXISTS ((TABLE migrated EXCEPT TABLE payment_operations)
                        UNION ALL (TABLE payment_operations EXCEPT TABLE migrated));
    ASSERT (SELECT count(*) FROM payment_operations) = 7;
    ASSERT NOT EXISTS (
        TABLE expected EXCEPT
        SELECT payment_id, action, status, send_count, first_sent_at, last_sent_at,
               next_action_at, failure_reason, first_sent_at + interval '24 hours', idempotency_key
        FROM payment_operations
    );
END $$;
SQL
# Обновление с 008 сохраняет заказы и применяет новую функцию снятия брони.
docker exec "$container" createdb -U postgres expiry_upgrade
for script in db/migrations/00[1-8]_*.sql; do
    run_sql expiry_upgrade -f "/database/migrations/${script##*/}"
done
run_sql expiry_upgrade <<'SQL'
INSERT INTO orders (contact_phone, created_at, held_until)
VALUES ('123', now() - interval '20 minutes', now() - interval '5 minutes');
\i /database/setup.sql
\i /database/setup.sql
DO $$
BEGIN
    ASSERT expire_orders() = 1;
    ASSERT EXISTS (SELECT FROM orders WHERE id = 1 AND status = 'expired');
    ASSERT expire_orders() = 0;
END $$;
SQL
echo "001–010 OK"

#!/usr/bin/env bash
# Две истории схемы, отдельный одноразовый PostgreSQL без портов и рабочих томов.
set -euo pipefail
cd "$(dirname "$0")/.."
for revision in b7d4348 d6636e6; do
    git cat-file -e "$revision:db/setup.sql"
done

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
for revision in b7d4348 d6636e6; do
    git archive "$revision" db | docker exec -i "$container" tar -xf - -C /tmp
    docker exec "$container" createdb -U postgres "$revision"
    run_sql "$revision" -f /tmp/db/setup.sql -f /tmp/db/seed_scenarios.sql
    run_sql "$revision" <<'SQL'
CREATE TEMP TABLE saved AS SELECT id, order_id, amount, status FROM payments;
SELECT to_regclass('public.artists') IS NOT NULL AS old_release \gset
\if :old_release
    INSERT INTO artists (full_name) VALUES ('Тест');
    INSERT INTO event_artists SELECT min(id), 1 FROM events;
    UPDATE payments SET provider = 'yookassa_test', provider_txn_id = 'emulator-old',
        return_url = 'test', external_payment_id = 'external-1' WHERE id = 1;
\endif
\i /database/setup.sql
\i /database/setup.sql
DO $$
BEGIN
    ASSERT (SELECT array_agg(version ORDER BY version) FROM schema_migrations) = ARRAY[1,2,3,4,5,6,8];
    ASSERT to_regclass('public.v_draft_events') IS NULL;
    ASSERT to_regclass('public.artists') IS NULL;
    ASSERT to_regprocedure('public.request_checkout(integer,integer,text)') IS NULL;
    ASSERT to_regprocedure('public.guard_event_layout()') IS NOT NULL;
    ASSERT (SELECT count(*) FROM pg_views WHERE schemaname = 'public' AND viewname LIKE 'report_%') = 8;
    ASSERT NOT EXISTS (
        SELECT FROM saved s FULL JOIN payments p USING (id)
        WHERE (s.order_id, s.amount, s.status) IS DISTINCT FROM (p.order_id, p.amount, p.status)
    );
    IF current_database() = 'b7d4348' THEN
        ASSERT (SELECT count(*) FROM coursework_legacy.event_artists) = 1;
        ASSERT (SELECT external_payment_id FROM coursework_legacy.payment_details WHERE id = 1) = 'external-1';
        ASSERT (SELECT provider_txn_id FROM payments WHERE id = 1) NOT LIKE 'emulator-%';
    END IF;
END $$;
SQL
    echo "$revision OK"
done

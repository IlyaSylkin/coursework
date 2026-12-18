\set ON_ERROR_STOP on
BEGIN;

-- При первом запуске создаём исходную схему и журнал миграций.
SELECT to_regclass('public.schema_migrations') IS NULL AS needs_initial \gset
\if :needs_initial
    \ir migrations/001_initial.sql
\endif

-- Применяем пропущенные версии по порядку. Ошибка откатывает весь текущий запуск.
SELECT
    NOT EXISTS (SELECT FROM schema_migrations WHERE version = 2) AS needs_booking,
    NOT EXISTS (SELECT FROM schema_migrations WHERE version = 3) AS needs_refunds,
    NOT EXISTS (SELECT FROM schema_migrations WHERE version = 4) AS needs_money_flow,
    NOT EXISTS (SELECT FROM schema_migrations WHERE version = 5) AS needs_analytics,
    NOT EXISTS (SELECT FROM schema_migrations WHERE version = 6) AS needs_seating_integrity,
    NOT EXISTS (SELECT FROM schema_migrations WHERE version = 7) AS needs_payment_operations,
    -- В ранней сборке номер 8 был занят служебным скриптом.
    NOT EXISTS (SELECT FROM schema_migrations WHERE version = 8)
        OR EXISTS (SELECT FROM information_schema.columns WHERE table_schema = 'public'
                   AND table_name = 'payments' AND column_name = 'authorization_key') AS needs_operation_keys,
    NOT EXISTS (SELECT FROM schema_migrations WHERE version = 9) AS needs_expire_orders,
    NOT EXISTS (SELECT FROM schema_migrations WHERE version = 10) AS needs_checkout
\gset

\if :needs_booking
    \ir migrations/002_booking.sql
\endif
\if :needs_refunds
    \ir migrations/003_refund_attempts.sql
\endif
\if :needs_money_flow
    \ir migrations/004_money_flow.sql
\endif
\if :needs_analytics
    \ir migrations/005_analytics.sql
\endif
\if :needs_seating_integrity
    \ir migrations/006_seating_integrity.sql
\endif
\if :needs_payment_operations
    \ir migrations/007_payment_operations.sql
\endif

\if :needs_operation_keys
    \ir migrations/008_operation_keys.sql
\endif
\if :needs_expire_orders
    \ir migrations/009_expire_orders.sql
\endif
\if :needs_checkout
    \ir migrations/010_checkout.sql
\endif

COMMIT;

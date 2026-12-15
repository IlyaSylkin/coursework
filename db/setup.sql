\set ON_ERROR_STOP on
\if :{?migration_transaction}
\else
    BEGIN;
\endif
SELECT to_regclass('public.schema_migrations') IS NULL AS needs_initial \gset
\if :needs_initial
    \ir migrations/001_initial.sql
\endif
SELECT NOT EXISTS (SELECT FROM schema_migrations WHERE version = 2) AS needs_booking,
       NOT EXISTS (SELECT FROM schema_migrations WHERE version = 3) AS needs_refunds,
       NOT EXISTS (SELECT FROM schema_migrations WHERE version = 4) AS needs_money_flow,
       NOT EXISTS (SELECT FROM schema_migrations WHERE version = 8) AS needs_reconcile \gset
\if :needs_booking
    \ir migrations/002_booking.sql
\endif
\if :needs_refunds
    \ir migrations/003_refund_attempts.sql
\endif
\if :needs_money_flow
    \ir migrations/004_money_flow.sql
\endif
-- 007 зарезервирована за прежней версией защиты рассадки.
\if :needs_reconcile
    \ir migrations/008_reconcile.sql
\endif
SELECT NOT EXISTS (SELECT FROM schema_migrations WHERE version = 5) AS needs_analytics,
       NOT EXISTS (SELECT FROM schema_migrations WHERE version = 6) AS needs_seating_integrity \gset
\if :needs_analytics
    \ir migrations/005_analytics.sql
\endif
\if :needs_seating_integrity
    \ir migrations/006_seating_integrity.sql
\endif
\if :needs_reconcile
    INSERT INTO schema_migrations (version) VALUES (8);
\endif
\if :{?migration_transaction}
\else
    COMMIT;
\endif

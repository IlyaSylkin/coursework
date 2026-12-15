-- В b7d4348 версия 5 обозначала интеграцию ЮKassa, 6 и 7 — отчёты и рассадку.
-- В d6636e6 те же отчёты и рассадка получили номера 5 и 6. Сначала
-- распознаём старую схему по полю provider, затем setup проверяет версии 5 и 6.
DO $$
DECLARE
    has_checkout boolean := EXISTS (
        SELECT FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'payments' AND column_name = 'provider'
    );
BEGIN
    IF to_regclass('public.artists') IS NOT NULL OR has_checkout THEN
        CREATE SCHEMA coursework_legacy;
        REVOKE ALL ON SCHEMA coursework_legacy FROM PUBLIC;
        CREATE TABLE coursework_legacy.schema_migrations AS TABLE public.schema_migrations;
    END IF;

    IF to_regclass('public.artists') IS NOT NULL THEN
        -- Архив связей не должен меняться при последующем удалении черновика.
        ALTER TABLE public.event_artists DROP CONSTRAINT event_artists_event_id_fkey;
        ALTER TABLE public.event_artists SET SCHEMA coursework_legacy;
        ALTER TABLE public.artists SET SCHEMA coursework_legacy;
    END IF;
    DROP VIEW IF EXISTS public.v_draft_events;

    IF has_checkout THEN
        LOCK TABLE payments, refunds IN ACCESS EXCLUSIVE MODE;
        IF EXISTS (
            SELECT FROM payments p
            WHERE p.provider = 'yookassa_test' AND (
                p.status IN ('created', 'accepted', 'voiding')
                OR EXISTS (SELECT FROM refunds r WHERE r.payment_id = p.id AND r.status = 'pending')
            )
        ) THEN
            RAISE EXCEPTION 'Есть незавершённые операции ЮKassa. Сверьте их в прежней версии перед обновлением.';
        END IF;

        CREATE TABLE coursework_legacy.payment_details AS
        SELECT id, provider, provider_txn_id, external_payment_id, confirmation_url,
               return_url, authorization_first_sent_at, next_check_at, provider_review_reason
        FROM payments;
        -- Старый request_checkout создавал ID с тем же префиксом, что и эмулятор.
        -- Исключаем такие операции из его очереди. Исходный ID сохранён в архиве.
        UPDATE payments SET provider_txn_id = 'yookassa_test-' || id
        WHERE provider = 'yookassa_test' AND provider_txn_id LIKE 'emulator-%';
        DROP FUNCTION public.request_checkout(integer, integer, text);
        ALTER TABLE payments
            DROP COLUMN provider, DROP COLUMN external_payment_id, DROP COLUMN confirmation_url,
            DROP COLUMN return_url, DROP COLUMN authorization_first_sent_at,
            DROP COLUMN next_check_at, DROP COLUMN provider_review_reason;

        DELETE FROM schema_migrations WHERE version = 5;
        -- При прерванном обновлении номер 6 мог уже обозначать защиту
        -- рассадки. Фактическое наличие отчётов различает эти варианты.
        IF to_regclass('public.report_inventory') IS NOT NULL THEN
            UPDATE schema_migrations SET version = 5 WHERE version = 6;
        END IF;
        UPDATE schema_migrations SET version = 6 WHERE version = 7;
    END IF;
END $$;

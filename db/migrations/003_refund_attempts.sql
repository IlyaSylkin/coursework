-- Переход от одного возврата на позицию к обязательствам по разным причинам.
ALTER TABLE refunds
    ADD COLUMN reason text NOT NULL DEFAULT 'customer_request',
    ADD CHECK (reason IN ('customer_request', 'event_cancelled', 'unavailable_after_payment')),
    ADD UNIQUE (order_item_id, reason),
    DROP CONSTRAINT refunds_order_item_id_key;

-- Повтор отправки с тем же ключом увеличивает send_count в существующей попытке.
CREATE TABLE refund_attempts (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    refund_id integer NOT NULL REFERENCES refunds (id) ON DELETE RESTRICT,
    provider_refund_id text UNIQUE,
    idempotency_key uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
    status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'sent', 'succeeded', 'canceled', 'review')),
    created_at timestamptz NOT NULL DEFAULT now(),
    first_sent_at timestamptz,
    last_sent_at timestamptz,
    send_count integer NOT NULL DEFAULT 0 CHECK (send_count >= 0),
    next_action_at timestamptz NOT NULL DEFAULT now(),
    failure_reason text,
    CHECK (status NOT IN ('sent', 'succeeded') OR provider_refund_id IS NOT NULL),
    CHECK ((send_count = 0 AND first_sent_at IS NULL AND last_sent_at IS NULL)
        OR (send_count > 0 AND first_sent_at IS NOT NULL AND last_sent_at IS NOT NULL
            AND last_sent_at >= first_sent_at))
);
-- Новая попытка допустима только после отмены предыдущей. Успех исключает повторную выплату.
CREATE UNIQUE INDEX refund_attempts_one_unresolved ON refund_attempts (refund_id)
    WHERE status IN ('pending', 'sent', 'review', 'succeeded');
CREATE INDEX refund_attempts_due_idx ON refund_attempts (next_action_at, id)
    WHERE status IN ('pending', 'sent');

-- После перезапуска обработчик найдёт отмены, у которых processed_at ещё не заполнено.
CREATE TABLE event_cancellations (
    event_id integer PRIMARY KEY REFERENCES events (id) ON DELETE RESTRICT,
    reason text NOT NULL CHECK (length(btrim(reason)) > 0),
    created_at timestamptz NOT NULL DEFAULT now(),
    processed_at timestamptz CHECK (processed_at >= created_at)
);

INSERT INTO schema_migrations (version) VALUES (3);

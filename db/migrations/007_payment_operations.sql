-- В одной попытке оплаты у авторизации, списания и снятия блокировки разные повторы.
-- До миграции 008 ключи хранятся в payments. Эмулятор различает операции по (action, key).
CREATE TABLE payment_operations (
    payment_id integer NOT NULL REFERENCES payments (id) ON DELETE RESTRICT,
    action text NOT NULL CHECK (action IN ('authorize', 'capture', 'void')),
    status text NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'succeeded', 'failed', 'review')),
    send_count integer NOT NULL DEFAULT 0 CHECK (send_count >= 0),
    first_sent_at timestamptz,
    last_sent_at timestamptz,
    next_action_at timestamptz DEFAULT now(),
    retry_until timestamptz,
    failure_reason text,
    PRIMARY KEY (payment_id, action),
    CHECK ((status = 'pending') = (next_action_at IS NOT NULL)),
    CHECK (status NOT IN ('failed', 'review') OR failure_reason IS NOT NULL),
    CHECK (
        (send_count = 0 AND first_sent_at IS NULL AND last_sent_at IS NULL)
        OR (send_count > 0 AND first_sent_at IS NOT NULL AND last_sent_at IS NOT NULL
            AND last_sent_at >= first_sent_at AND retry_until IS NOT NULL)
    )
);

-- Пока исход операции неизвестен, вторая команда по этому платежу запрещена.
CREATE UNIQUE INDEX one_open_payment_operation ON payment_operations (payment_id)
    WHERE status IN ('pending', 'review');
CREATE INDEX payment_operations_due_idx ON payment_operations (next_action_at, payment_id)
    WHERE status = 'pending';

-- Старая схема не считала отправки. Отсчитываем безопасное окно от записи команды.
-- Завершённые платежи и учебные данные без ключа не отправляем.
INSERT INTO payment_operations (payment_id, action, retry_until)
SELECT id,
       CASE status WHEN 'created' THEN 'authorize' WHEN 'accepted' THEN 'capture' ELSE 'void' END,
       coalesce(capture_requested_at, created_at) + interval '24 hours'
FROM payments
WHERE status IN ('created', 'accepted', 'voiding') AND authorization_key IS NOT NULL;

-- По статусу платежа завершает предыдущую команду и при необходимости создаёт authorize, capture или void.
CREATE FUNCTION schedule_payment_operation() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    reason text;
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF NEW.status = OLD.status THEN
            RETURN NULL;
        END IF;
        reason := CASE
            WHEN NEW.status = 'declined' THEN 'Авторизация отклонена'
            WHEN OLD.status = 'accepted' AND NEW.status = 'cancelled' THEN 'Списание отклонено'
            WHEN OLD.status = 'voiding' AND NEW.status = 'captured' THEN 'Деньги уже списаны'
        END;
        UPDATE payment_operations
        SET status = CASE WHEN reason IS NULL THEN 'succeeded' ELSE 'failed' END,
            failure_reason = reason,
            next_action_at = NULL
        WHERE payment_id = NEW.id AND status IN ('pending', 'review');
    END IF;

    IF NEW.authorization_key IS NOT NULL AND NEW.status IN ('created', 'accepted', 'voiding') THEN
        INSERT INTO payment_operations (payment_id, action)
        VALUES (NEW.id, CASE NEW.status
            WHEN 'created' THEN 'authorize'
            WHEN 'accepted' THEN 'capture'
            ELSE 'void'
        END);
    END IF;
    RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION schedule_payment_operation() FROM PUBLIC;
CREATE TRIGGER payment_operation_on_transition
AFTER INSERT OR UPDATE OF status ON payments
FOR EACH ROW EXECUTE FUNCTION schedule_payment_operation();

INSERT INTO schema_migrations (version) VALUES (7);

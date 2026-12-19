-- Каждая команда хранит свой ключ. У старых authorize и void UUID мог совпадать:
-- эмулятор всегда различал запросы по паре (действие, ключ).
ALTER TABLE payment_operations
    -- Проверка из 007 зависит от retry_until. Ниже заменяем её в той же транзакции.
    DROP CONSTRAINT payment_operations_check2,
    ADD COLUMN idempotency_key uuid,
    ADD COLUMN created_at timestamptz;

-- Переносим известные ключи завершённых команд без повторной постановки в очередь.
-- Число отправок до 007 неизвестно. Для них счётчик остаётся нулевым.
INSERT INTO payment_operations (payment_id, action, status, next_action_at, failure_reason)
SELECT id, 'authorize', CASE WHEN status = 'declined' THEN 'failed' ELSE 'succeeded' END,
       NULL, CASE WHEN status = 'declined' THEN 'Авторизация отклонена' END
FROM payments
WHERE authorization_key IS NOT NULL AND status <> 'created'
ON CONFLICT (payment_id, action) DO NOTHING;

INSERT INTO payment_operations (payment_id, action, status, next_action_at, failure_reason)
SELECT id, 'capture', CASE WHEN status = 'captured' THEN 'succeeded' ELSE 'failed' END,
       NULL, CASE WHEN status = 'cancelled' THEN 'Списание отклонено' END
FROM payments
WHERE capture_key IS NOT NULL AND status IN ('captured', 'cancelled')
ON CONFLICT (payment_id, action) DO NOTHING;

-- У команд из 006 известна только нижняя граница времени первой отправки.
-- Сохраняем прежний конец окна даже при отсутствии истории отправок.
UPDATE payment_operations op
SET idempotency_key = CASE WHEN op.action = 'capture' THEN p.capture_key ELSE p.authorization_key END,
    created_at = CASE op.action
        WHEN 'capture' THEN coalesce(p.capture_requested_at, op.first_sent_at, p.created_at)
        WHEN 'void' THEN coalesce(op.first_sent_at, p.created_at)
        ELSE p.created_at
    END,
    first_sent_at = least(op.first_sent_at, op.retry_until - interval '24 hours')
FROM payments p
WHERE p.id = op.payment_id;

-- Если в старой БД ключ потерян, запрещаем автоматическую отправку с новым UUID.
UPDATE payment_operations
SET idempotency_key = gen_random_uuid(),
    status = CASE WHEN status = 'pending' THEN 'review' ELSE status END,
    next_action_at = NULL,
    failure_reason = coalesce(failure_reason, 'Нет исходного ключа операции')
WHERE idempotency_key IS NULL;

ALTER TABLE payment_operations
    DROP COLUMN retry_until,
    ALTER COLUMN idempotency_key SET DEFAULT gen_random_uuid(),
    ALTER COLUMN idempotency_key SET NOT NULL,
    ALTER COLUMN created_at SET DEFAULT clock_timestamp(),
    ALTER COLUMN created_at SET NOT NULL,
    ADD UNIQUE (action, idempotency_key),
    ADD CONSTRAINT payment_operations_send_times CHECK (
        (send_count = 0 AND last_sent_at IS NULL)
        OR (send_count > 0 AND first_sent_at IS NOT NULL AND last_sent_at IS NOT NULL
            AND last_sent_at >= first_sent_at)
    );

ALTER TABLE payments
    DROP COLUMN authorization_key,
    DROP COLUMN capture_key,
    DROP COLUMN capture_requested_at;

-- Фиксирует отказ в авторизации или выбирает между списанием и снятием блокировки по сроку брони и сумме.
CREATE OR REPLACE FUNCTION record_authorization(p_payment_id integer, p_accepted boolean) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    purchase orders%ROWTYPE;
    attempt payments%ROWTYPE;
BEGIN
    -- 1. Блокируем сначала заказ, затем платёж. Так авторизация согласуется со снятием брони.
    SELECT o.* INTO STRICT purchase FROM orders o JOIN payments p ON p.order_id = o.id
    WHERE p.id = p_payment_id FOR UPDATE OF o;
    SELECT * INTO STRICT attempt FROM payments WHERE id = p_payment_id FOR UPDATE;

    -- 2. Пропускаем повтор ответа. После отказа новая попытка возможна, пока действует бронь.
    IF attempt.status <> 'created' THEN RETURN; END IF;
    IF NOT p_accepted THEN
        UPDATE payments SET status = 'declined' WHERE id = p_payment_id;
    ELSIF purchase.status = 'held' AND purchase.held_until > clock_timestamp()
        AND attempt.amount = (SELECT sum(price - discount) FROM order_items
                              WHERE order_id = purchase.id AND status = 'held') THEN
        -- 3. Бронь действует и сумма совпала. Таймер пропустит paying, триггер создаст capture.
        UPDATE orders SET status = 'paying' WHERE id = purchase.id;
        UPDATE payments SET status = 'accepted' WHERE id = p_payment_id;
    ELSE
        -- 4. Деньги заблокированы, но списывать их нельзя. Триггер поставит команду void.
        UPDATE payments SET status = 'voiding' WHERE id = p_payment_id;
    END IF;
END $$;

-- Завершает предыдущую команду платежа и создаёт следующую с отдельным ключом идемпотентности.
CREATE OR REPLACE FUNCTION schedule_payment_operation() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    reason text;
BEGIN
    -- Смена статуса платежа завершает предыдущую команду. Повтор того же статуса пропускаем.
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

    -- В той же транзакции создаём следующую команду со своим UUID. Отправка начнётся после COMMIT.
    -- При INSERT начинаем с created. Уже оплаченные заказы при загрузке пропускаем.
    IF NEW.status = 'created' OR (TG_OP = 'UPDATE' AND NEW.status IN ('accepted', 'voiding')) THEN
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

INSERT INTO schema_migrations (version) VALUES (8)
ON CONFLICT (version) DO UPDATE SET applied_at = excluded.applied_at;

-- Внешний ID появляется при создании платежа у провайдера. До ответа известен только наш ID.
ALTER TABLE payments
    DISABLE TRIGGER payment_operation_on_transition;
ALTER TABLE payments
    DROP CONSTRAINT payments_status_check,
    DROP CONSTRAINT payments_check,
    ALTER COLUMN provider_txn_id DROP NOT NULL,
    ADD COLUMN provider text NOT NULL DEFAULT 'fixture'
        CHECK (provider IN ('fixture', 'emulator', 'yookassa_test')),
    ADD COLUMN return_url text,
    ADD COLUMN confirmation_url text,
    ADD COLUMN next_check_at timestamptz,
    ADD COLUMN expires_at timestamptz,
    ADD COLUMN cancellation_reason text,
    ADD COLUMN review_reason text;
DROP INDEX one_payment_in_progress, one_capture_per_order, payments_captured_date_idx;

-- У старых команд оставляем прежние ключи и времена отправки. Данные для отчётов в сеть не уходят.
ALTER TABLE payment_operations DROP CONSTRAINT payment_operations_action_check;
UPDATE payment_operations SET action = CASE action WHEN 'authorize' THEN 'create' ELSE 'cancel' END
WHERE action IN ('authorize', 'void');
ALTER TABLE payment_operations ADD CHECK (action IN ('create', 'capture', 'cancel'));

UPDATE payments SET
    provider = CASE WHEN provider_txn_id LIKE 'emulator-%' THEN 'emulator' ELSE 'fixture' END,
    status = CASE status
        WHEN 'created' THEN 'created'
        WHEN 'captured' THEN 'succeeded'
        WHEN 'accepted' THEN 'waiting_for_capture'
        WHEN 'voiding' THEN 'waiting_for_capture'
        ELSE 'canceled'
    END;

ALTER TABLE payments
    ADD CHECK (status IN ('created', 'pending', 'waiting_for_capture', 'succeeded', 'canceled')),
    ADD CHECK ((status = 'succeeded') = (captured_at IS NOT NULL)),
    ADD CHECK (status = 'created' OR provider_txn_id IS NOT NULL),
    ADD CHECK (provider <> 'yookassa_test' OR return_url IS NOT NULL),
    ADD CHECK (confirmation_url IS NULL OR (provider = 'yookassa_test' AND status = 'pending')),
    ADD CHECK ((status = 'pending' AND review_reason IS NULL) = (next_check_at IS NOT NULL));
CREATE UNIQUE INDEX one_payment_in_progress ON payments (order_id)
    WHERE status IN ('created', 'pending', 'waiting_for_capture');
CREATE UNIQUE INDEX one_capture_per_order ON payments (order_id) WHERE status = 'succeeded';
CREATE INDEX payments_captured_date_idx ON payments (captured_at, order_id) WHERE status = 'succeeded';
CREATE INDEX payments_due_idx ON payments (next_check_at, id) WHERE status = 'pending';

-- Ставит в очередь create для нового платежа. После блокировки денег выбирает capture или cancel по статусу заказа.
CREATE OR REPLACE FUNCTION schedule_payment_operation() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status = 'created' AND NEW.provider <> 'fixture' THEN
            INSERT INTO payment_operations (payment_id, action) VALUES (NEW.id, 'create');
        END IF;
        RETURN NULL;
    END IF;
    IF NEW.status = OLD.status THEN RETURN NULL; END IF;

    -- Успешное создание платежа ещё не означает, что деньги списаны.
    UPDATE payment_operations
    SET status = CASE WHEN (action = 'capture' AND NEW.status = 'canceled')
                        OR (action = 'cancel' AND NEW.status = 'succeeded')
                      THEN 'failed' ELSE 'succeeded' END,
        failure_reason = CASE
            WHEN action = 'capture' AND NEW.status = 'canceled' THEN 'Списание отклонено'
            WHEN action = 'cancel' AND NEW.status = 'succeeded' THEN 'Деньги уже списаны'
        END,
        next_action_at = NULL
    WHERE payment_id = NEW.id AND status IN ('pending', 'review');

    -- Решение о списании уже принято под блокировкой заказа в record_authorization.
    IF NEW.status = 'waiting_for_capture' THEN
        INSERT INTO payment_operations (payment_id, action)
        SELECT NEW.id, CASE WHEN status = 'paying' THEN 'capture' ELSE 'cancel' END
        FROM orders WHERE id = NEW.order_id;
    END IF;
    RETURN NULL;
END $$;
ALTER TABLE payments ENABLE TRIGGER payment_operation_on_transition;

DROP FUNCTION request_payment(integer, integer);

-- Проверяет бронь и создаёт попытку оплаты либо возвращает ID текущего или уже успешного платежа.
CREATE OR REPLACE FUNCTION request_payment(p_order_id integer, p_user_id integer,
                                           p_provider text DEFAULT 'emulator', p_return_url text DEFAULT NULL) RETURNS integer
LANGUAGE plpgsql AS $$
DECLARE
    purchase orders%ROWTYPE;
    payment_id integer;
    total numeric;
BEGIN
    -- 1. Проверяем владельца и блокируем заказ, чтобы два нажатия обработались по очереди.
    SELECT * INTO purchase FROM orders WHERE id = p_order_id AND user_id = p_user_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Заказ не найден' USING ERRCODE = 'P0002';
    END IF;

    -- 2. При повторном запросе возвращаем ID платежа, который ещё в работе или уже проведён.
    SELECT id INTO payment_id FROM payments WHERE order_id = p_order_id
        AND status IN ('created', 'pending', 'waiting_for_capture', 'succeeded');
    IF FOUND THEN RETURN payment_id; END IF;

    -- 3. Проверяем срок брони после ожидания блокировки.
    IF purchase.status <> 'held' OR purchase.held_until <= clock_timestamp() THEN
        RAISE EXCEPTION 'Бронь недоступна к оплате' USING ERRCODE = '23514';
    END IF;

    -- 4. Все мероприятия в брони должны оставаться опубликованными.
    IF EXISTS (
        SELECT 1 FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
        JOIN events e ON e.id = loc.event_id
        WHERE i.order_id = p_order_id AND i.status = 'held' AND e.status <> 'published'
    ) THEN
        RAISE EXCEPTION 'Одно из мероприятий недоступно к оплате' USING ERRCODE = '23514';
    END IF;

    -- 5. Считаем сумму по ценам и скидкам, зафиксированным при бронировании.
    SELECT sum(price - discount) INTO total FROM order_items WHERE order_id = p_order_id AND status = 'held';
    IF total IS NULL OR total < 1 THEN
        RAISE EXCEPTION 'В заказе нет удерживаемых мест' USING ERRCODE = '23514';
    END IF;

    -- При минимальной ставке возврата 30 % сумма и остаток должны достигать рубля.
    IF p_provider NOT IN ('emulator', 'yookassa_test') OR (p_provider = 'yookassa_test' AND
        (p_return_url IS NULL OR EXISTS (SELECT FROM order_items WHERE order_id = p_order_id
                                         AND round((price - discount) * 0.30, 2) < 1))) THEN
        RAISE EXCEPTION 'Проверьте провайдера, адрес возврата и минимальную сумму возврата 1 ₽' USING ERRCODE = '23514';
    END IF;

    -- 6. Сохраняем неизменяемые параметры запроса. Триггер создаёт команду create со своим ключом.
    INSERT INTO payments (order_id, provider, return_url, status, amount)
    VALUES (p_order_id, p_provider, p_return_url, 'created', total) RETURNING id INTO payment_id;
    RETURN payment_id;
END $$;

-- Фиксирует ответ провайдера. Перед переходом заказа в paying проверяет срок брони, сумму и доступность событий.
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
    IF attempt.status <> 'pending' THEN RETURN; END IF;
    IF NOT p_accepted THEN
        UPDATE payments SET status = 'canceled', next_check_at = NULL, confirmation_url = NULL WHERE id = p_payment_id;
        RETURN;
    END IF;

    -- 3. После подтверждения карты заново сверяем срок, сумму и доступность мероприятий.
    IF purchase.status = 'held' AND purchase.held_until > clock_timestamp()
       AND attempt.amount = (SELECT sum(price - discount) FROM order_items
                             WHERE order_id = purchase.id AND status = 'held')
       AND NOT EXISTS (
           SELECT FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
           JOIN events e ON e.id = loc.event_id
           WHERE i.order_id = purchase.id AND (e.status <> 'published' OR e.starts_at <= clock_timestamp())
       ) THEN
        UPDATE orders SET status = 'paying' WHERE id = purchase.id;
    END IF;

    -- 4. В этой же транзакции триггер ставит capture для paying или cancel для недоступной брони.
    UPDATE payments SET status = 'waiting_for_capture', confirmation_url = NULL, next_check_at = NULL
    WHERE id = p_payment_id;
END $$;

-- Фиксирует результат списания. При успехе выдаёт билеты или оформляет возврат за недоступные позиции.
CREATE OR REPLACE FUNCTION record_capture(p_payment_id integer, p_succeeded boolean) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    purchase orders%ROWTYPE;
    attempt payments%ROWTYPE;
    item record;
BEGIN
    -- 1. Узнаём заказ и блокируем его мероприятия по возрастанию ID до конца выдачи.
    SELECT * INTO STRICT attempt FROM payments WHERE id = p_payment_id;
    PERFORM e.id FROM events e WHERE e.id IN (
        SELECT loc.event_id FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
        WHERE i.order_id = attempt.order_id
    ) ORDER BY e.id FOR SHARE;

    -- 2. Под блокировкой перечитываем платёж и пропускаем уже обработанный ответ.
    SELECT * INTO STRICT purchase FROM orders WHERE id = attempt.order_id FOR UPDATE;
    SELECT * INTO STRICT attempt FROM payments WHERE id = p_payment_id FOR UPDATE;
    IF attempt.status <> 'waiting_for_capture' THEN RETURN; END IF;

    -- 3. Если списания не было, проверяем, можно ли сохранить бронь для повторной оплаты.
    IF NOT p_succeeded THEN
        UPDATE payments SET status = 'canceled' WHERE id = p_payment_id;
        IF purchase.status IN ('held', 'paying') AND EXISTS (
            SELECT 1 FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
            JOIN events e ON e.id = loc.event_id WHERE i.order_id = purchase.id AND e.status = 'cancelled'
        ) THEN
            UPDATE orders SET status = 'cancelled' WHERE id = purchase.id;
            UPDATE order_items SET status = 'cancelled' WHERE order_id = purchase.id AND status = 'held';
        ELSIF purchase.status = 'paying' AND purchase.held_until > clock_timestamp() THEN
            UPDATE orders SET status = 'held' WHERE id = purchase.id;
        ELSIF purchase.status IN ('held', 'paying') THEN
            UPDATE orders SET status = 'expired' WHERE id = purchase.id;
            UPDATE order_items SET status = 'expired' WHERE order_id = purchase.id AND status = 'held';
        END IF;
        RETURN;
    END IF;

    -- 4. Фиксируем списание по заказу. Решение о выдаче принимаем для каждой позиции.
    UPDATE payments SET status = 'succeeded', captured_at = clock_timestamp() WHERE id = p_payment_id;
    UPDATE orders SET status = 'paid' WHERE id = purchase.id;
    FOR item IN
        SELECT i.id, i.status, i.price - i.discount AS amount, e.status AS event_status, e.starts_at
        FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
        JOIN events e ON e.id = loc.event_id WHERE i.order_id = purchase.id
        ORDER BY i.id FOR UPDATE OF i
    LOOP
        -- 5. Выдаём билет, если место всё ещё удерживается и событие доступно.
        IF purchase.status = 'paying' AND item.status = 'held'
           AND item.event_status = 'published' AND item.starts_at > clock_timestamp() THEN
            UPDATE order_items SET status = 'sold' WHERE id = item.id;
            INSERT INTO tickets (id) VALUES (item.id);
        ELSE
            -- 6. Если событие успели отменить или место недоступно, возвращаем деньги без выпуска билета.
            UPDATE order_items SET status = 'cancelled' WHERE id = item.id;
            PERFORM register_refund(item.id, p_payment_id,
                CASE WHEN item.event_status = 'cancelled' THEN 'event_cancelled' ELSE 'unavailable_after_payment' END,
                100, item.amount);
        END IF;
    END LOOP;
END $$;

-- Разрешает выдачу билета только для проданной позиции после полного списания по заказу.
CREATE OR REPLACE FUNCTION check_ticket_issue() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    purchase orders%ROWTYPE;
    item order_items%ROWTYPE;
    total numeric;
BEGIN
    -- 1. По ID билета находим позицию. Блокируем сначала заказ, затем перечитываем позицию.
    SELECT * INTO STRICT item FROM order_items WHERE id = NEW.id;
    SELECT * INTO STRICT purchase FROM orders WHERE id = item.order_id FOR UPDATE;
    SELECT * INTO STRICT item FROM order_items WHERE id = NEW.id FOR UPDATE;

    -- 2. Выдать билет можно только на проданную позицию оплаченного заказа.
    IF NEW.status <> 'active' OR item.status <> 'sold' OR purchase.status <> 'paid' THEN
        RAISE EXCEPTION 'Для выдачи требуется проданная позиция оплаченного заказа' USING ERRCODE = '23514';
    END IF;

    -- 3. Сверяем списание со стоимостью всего заказа с учётом скидок.
    SELECT sum(price - discount) INTO total FROM order_items WHERE order_id = purchase.id;
    IF total <= 0 OR NOT EXISTS (
        SELECT FROM payments WHERE order_id = purchase.id AND status = 'succeeded' AND amount = total
    ) THEN
        RAISE EXCEPTION 'Нет полного списания по заказу %', purchase.id USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;

-- Проверяет остаток по позиции и платежу и регистрирует обязательство один раз для каждой причины возврата.
CREATE OR REPLACE FUNCTION register_refund(p_item integer, p_payment integer, p_reason text, p_rate integer, p_amount numeric)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
    payment payments%ROWTYPE;
    item order_items%ROWTYPE;
    refund_id integer;
    item_refunded numeric;
    payment_refunded numeric;
BEGIN
    -- 1. Блокируем платёж, чтобы параллельные возвраты не потратили один остаток дважды.
    SELECT * INTO STRICT payment FROM payments WHERE id = p_payment FOR UPDATE;
    SELECT * INTO STRICT item FROM order_items WHERE id = p_item;

    -- 2. По одной позиции и причине создаём только одно обязательство.
    SELECT id INTO refund_id FROM refunds WHERE order_item_id = p_item AND reason = p_reason;
    IF FOUND THEN RETURN refund_id; END IF;
    IF payment.status <> 'succeeded' OR item.order_id <> payment.order_id THEN
        RAISE EXCEPTION 'Подтверждённое списание по позиции не найдено' USING ERRCODE = '23514';
    END IF;

    -- 3. Проверяем оба лимита с учётом всех обязательств, включая ещё не выплаченные.
    SELECT coalesce(sum(amount), 0) INTO item_refunded FROM refunds WHERE order_item_id = p_item;
    SELECT coalesce(sum(amount), 0) INTO payment_refunded FROM refunds WHERE payment_id = p_payment;
    IF p_amount <= 0 OR item_refunded + p_amount > item.price - item.discount
       OR payment_refunded + p_amount > payment.amount THEN
        RAISE EXCEPTION 'Сумма возврата превышает оплаченный остаток' USING ERRCODE = '23514';
    END IF;

    -- 4. Сохраняем сумму к возврату. Попытки выплаты обработчик запишет в refund_attempts.
    INSERT INTO refunds (order_item_id, payment_id, order_id, reason, rate, amount)
    VALUES (p_item, p_payment, item.order_id, p_reason, p_rate, p_amount) RETURNING id INTO refund_id;
    RETURN refund_id;
END $$;

-- Рассчитывает сумму возврата по времени до начала события. Принимая заявление, аннулирует билет и освобождает место.
CREATE OR REPLACE FUNCTION request_refund(p_ticket_id integer, p_user_id integer) RETURNS integer
LANGUAGE plpgsql AS $$
DECLARE
    event events%ROWTYPE;
    item order_items%ROWTYPE;
    issued tickets%ROWTYPE;
    payment_id integer;
    refund_id integer;
    rate integer;
    notice interval;
BEGIN
    -- 1. Находим позицию билета в заказе этого покупателя.
    SELECT i.* INTO item FROM order_items i JOIN orders o ON o.id = i.order_id
    JOIN tickets t ON t.id = i.id WHERE t.id = p_ticket_id AND o.user_id = p_user_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Билет не найден' USING ERRCODE = 'P0002'; END IF;

    -- 2. Согласуем возврат с отменой события и другими заявлениями по заказу.
    SELECT e.* INTO STRICT event FROM events e JOIN v_order_item_locations loc ON loc.event_id = e.id
    WHERE loc.order_item_id = item.id FOR SHARE OF e;
    PERFORM 1 FROM orders WHERE id = item.order_id FOR UPDATE;
    SELECT id INTO payment_id FROM payments WHERE order_id = item.order_id AND status = 'succeeded' FOR UPDATE;
    SELECT * INTO STRICT issued FROM tickets WHERE id = p_ticket_id FOR UPDATE;

    -- 3. При отмене события возврат оформляется автоматически.
    IF event.status = 'cancelled' THEN
        SELECT id INTO refund_id FROM refunds WHERE order_item_id = item.id
        ORDER BY (reason = 'event_cancelled') DESC, id LIMIT 1;
        IF FOUND THEN RETURN refund_id; END IF;
        RAISE EXCEPTION 'Возврат по отмене мероприятия обрабатывается автоматически' USING ERRCODE = '23514';
    END IF;

    -- 4. Проверяем повтор до проверки статуса билета. После первого заявления билет уже void.
    SELECT id INTO refund_id FROM refunds WHERE order_item_id = item.id AND reason = 'customer_request';
    IF FOUND THEN RETURN refund_id; END IF;
    IF issued.status <> 'active' OR payment_id IS NULL THEN
        RAISE EXCEPTION 'Билет нельзя сдать' USING ERRCODE = '23514';
    END IF;

    -- 5. Выбираем ставку по времени до начала. При отказе билет остаётся действующим.
    notice := event.starts_at - clock_timestamp();
    rate := CASE WHEN notice >= interval '240 hours' THEN 100
                 WHEN notice >= interval '120 hours' THEN 50
                 WHEN notice >= interval '72 hours' THEN 30 ELSE 0 END;
    IF rate = 0 THEN
        RAISE EXCEPTION 'До начала осталось меньше 72 часов' USING ERRCODE = '23514';
    END IF;

    -- 6. Одновременно сохраняем обязательство, аннулируем билет и освобождаем место.
    refund_id := register_refund(item.id, payment_id, 'customer_request', rate,
                                 round((item.price - item.discount) * rate / 100, 2));
    UPDATE tickets SET status = 'void' WHERE id = p_ticket_id;
    UPDATE order_items SET status = 'returned' WHERE id = item.id;
    RETURN refund_id;
END $$;

-- После отмены события снимает брони, аннулирует билеты и оформляет возврат остатка по оплаченным позициям.
CREATE OR REPLACE FUNCTION process_cancellation(p_event_id integer) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    item record;
    remainder numeric;
BEGIN
    -- 1. Берём событие и незавершённое задание. Повторный запуск после обработки ничего не меняет.
    PERFORM 1 FROM events WHERE id = p_event_id FOR UPDATE;
    PERFORM 1 FROM event_cancellations WHERE event_id = p_event_id AND processed_at IS NULL FOR UPDATE;
    IF NOT FOUND THEN RETURN; END IF;

    -- 2. Блокируем заказы в одном порядке, чтобы снизить риск взаимной блокировки.
    PERFORM o.id FROM orders o WHERE o.id IN (
        SELECT i.order_id FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
        WHERE loc.event_id = p_event_id
    ) ORDER BY o.id FOR UPDATE;

    -- 3. Отменяем весь заказ в held. Для paying ждём результата списания в record_capture.
    WITH no_charge AS (
        UPDATE orders o SET status = 'cancelled'
        WHERE o.status = 'held' AND EXISTS (
            SELECT 1 FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
            WHERE i.order_id = o.id AND i.status = 'held' AND loc.event_id = p_event_id
        ) RETURNING id
    )
    UPDATE order_items i SET status = 'cancelled' FROM no_charge o WHERE i.order_id = o.id AND i.status = 'held';

    -- 4. В оплаченных заказах аннулируем билеты только на отменённое событие.
    FOR item IN
        SELECT i.id, i.price - i.discount AS amount, p.id AS payment_id
        FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
        JOIN payments p ON p.order_id = i.order_id AND p.status = 'succeeded'
        WHERE loc.event_id = p_event_id ORDER BY p.id, i.id FOR UPDATE OF p, i
    LOOP
        UPDATE tickets SET status = 'void' WHERE id = item.id AND status = 'active';
        IF FOUND THEN UPDATE order_items SET status = 'returned' WHERE id = item.id; END IF;

        -- 5. Доплачиваем остаток с учётом уже назначенных возвратов, даже если они ещё pending.
        SELECT item.amount - coalesce(sum(amount), 0) INTO remainder FROM refunds WHERE order_item_id = item.id;
        IF remainder > 0 THEN
            PERFORM register_refund(item.id, item.payment_id, 'event_cancelled', 100, remainder);
        END IF;
    END LOOP;
    -- Задание завершено, когда все обязательства записаны. Выплаты могут ещё выполняться.
    UPDATE event_cancellations SET processed_at = clock_timestamp() WHERE event_id = p_event_id;
END $$;

CREATE OR REPLACE VIEW v_event_movements AS
SELECT loc.event_id, p.captured_at AS booked_at, i.price - i.discount AS amount
FROM payments p
JOIN order_items i ON i.order_id = p.order_id
JOIN v_order_item_locations loc ON loc.order_item_id = i.id
WHERE p.status = 'succeeded'
UNION ALL
SELECT loc.event_id, r.completed_at, -r.amount
FROM refunds r JOIN v_order_item_locations loc ON loc.order_item_id = r.order_item_id
WHERE r.status = 'done';

CREATE OR REPLACE VIEW v_ticket_register AS
WITH returned AS (
    SELECT order_item_id, sum(amount) AS amount FROM refunds WHERE status = 'done' GROUP BY order_item_id
)
SELECT t.id AS ticket_id, e.name AS event, loc.zone, loc.row_no, loc.seat_no,
       i.holder_first_name, i.holder_last_name, t.status, i.order_id, o.status AS order_status,
       i.price, i.discount, CASE WHEN p.id IS NULL THEN 0 ELSE i.price - i.discount END AS charged,
       coalesce(r.amount, 0) AS returned
FROM tickets t
JOIN order_items i ON i.id = t.id
JOIN v_order_item_locations loc ON loc.order_item_id = i.id
JOIN events e ON e.id = loc.event_id
JOIN orders o ON o.id = i.order_id
LEFT JOIN payments p ON p.order_id = o.id AND p.status = 'succeeded'
LEFT JOIN returned r ON r.order_item_id = i.id;

CREATE OR REPLACE VIEW report_zone_performance AS
WITH return_by_item AS (
    SELECT order_item_id, sum(amount) AS returned FROM refunds WHERE status = 'done' GROUP BY order_item_id
), zone_sales AS (
    SELECT loc.event_zone_id, count(*) AS paid_positions, sum(i.price - i.discount) AS charged,
           sum(coalesce(r.returned, 0)) AS refunded
    FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
    LEFT JOIN return_by_item r ON r.order_item_id = i.id
    WHERE EXISTS (SELECT 1 FROM payments p WHERE p.order_id = i.order_id AND p.status = 'succeeded')
    GROUP BY loc.event_zone_id
), summary AS (
    SELECT stock.event_id, stock.zone_id, stock.zone, stock.capacity,
           coalesce(s.paid_positions, 0) AS paid_positions,
           coalesce(s.charged, 0) AS charged, coalesce(s.refunded, 0) AS refunded,
           coalesce(s.charged - s.refunded, 0) AS net
    FROM report_inventory stock LEFT JOIN zone_sales s ON s.event_zone_id = stock.zone_id
)
SELECT *, dense_rank() OVER (PARTITION BY event_id ORDER BY net DESC) AS revenue_rank
FROM summary;

INSERT INTO schema_migrations (version) VALUES (10);

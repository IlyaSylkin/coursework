ALTER TABLE payments
    DROP CONSTRAINT payments_status_check,
    ADD CHECK (status IN ('created', 'accepted', 'voiding', 'captured', 'declined', 'cancelled')),
    ADD COLUMN authorization_key uuid UNIQUE DEFAULT gen_random_uuid();
CREATE UNIQUE INDEX one_payment_in_progress ON payments (order_id)
    WHERE status IN ('created', 'accepted', 'voiding');

CREATE FUNCTION request_payment(p_order_id integer, p_user_id integer) RETURNS integer
LANGUAGE plpgsql AS $$
DECLARE
    purchase orders%ROWTYPE;
    payment_id integer;
    total numeric;
BEGIN
    SELECT * INTO purchase FROM orders WHERE id = p_order_id AND user_id = p_user_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Заказ не найден' USING ERRCODE = 'P0002';
    END IF;
    SELECT id INTO payment_id FROM payments WHERE order_id = p_order_id
        AND status IN ('created', 'accepted', 'voiding', 'captured');
    IF FOUND THEN RETURN payment_id; END IF;
    IF purchase.status <> 'held' OR purchase.held_until <= clock_timestamp() THEN
        RAISE EXCEPTION 'Бронь недоступна к оплате' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1 FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
        JOIN events e ON e.id = loc.event_id
        WHERE i.order_id = p_order_id AND i.status = 'held' AND e.status <> 'published'
    ) THEN
        RAISE EXCEPTION 'Одно из мероприятий недоступно к оплате' USING ERRCODE = '23514';
    END IF;
    SELECT sum(price - discount) INTO total FROM order_items WHERE order_id = p_order_id AND status = 'held';
    IF total IS NULL OR total < 1 THEN
        RAISE EXCEPTION 'В заказе нет удерживаемых мест' USING ERRCODE = '23514';
    END IF;
    INSERT INTO payments (order_id, provider_txn_id, status, amount)
    VALUES (p_order_id, 'emulator-' || gen_random_uuid(), 'created', total) RETURNING id INTO payment_id;
    RETURN payment_id;
END $$;

CREATE FUNCTION record_authorization(p_payment_id integer, p_accepted boolean) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    purchase orders%ROWTYPE;
    attempt payments%ROWTYPE;
BEGIN
    SELECT o.* INTO STRICT purchase FROM orders o JOIN payments p ON p.order_id = o.id
    WHERE p.id = p_payment_id FOR UPDATE OF o;
    SELECT * INTO STRICT attempt FROM payments WHERE id = p_payment_id FOR UPDATE;
    IF attempt.status <> 'created' THEN RETURN; END IF;
    IF NOT p_accepted THEN
        UPDATE payments SET status = 'declined' WHERE id = p_payment_id;
    ELSIF purchase.status = 'held' AND purchase.held_until > clock_timestamp()
        AND attempt.amount = (SELECT sum(price - discount) FROM order_items
                              WHERE order_id = purchase.id AND status = 'held') THEN
        UPDATE orders SET status = 'paying' WHERE id = purchase.id;
        UPDATE payments SET status = 'accepted', capture_key = gen_random_uuid(),
            capture_requested_at = clock_timestamp() WHERE id = p_payment_id;
    ELSE
        UPDATE payments SET status = 'voiding' WHERE id = p_payment_id;
    END IF;
END $$;

CREATE FUNCTION register_refund(p_item integer, p_payment integer, p_reason text, p_rate integer, p_amount numeric)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
    payment payments%ROWTYPE;
    item order_items%ROWTYPE;
    refund_id integer;
    item_refunded numeric;
    payment_refunded numeric;
BEGIN
    SELECT * INTO STRICT payment FROM payments WHERE id = p_payment FOR UPDATE;
    SELECT * INTO STRICT item FROM order_items WHERE id = p_item;
    SELECT id INTO refund_id FROM refunds WHERE order_item_id = p_item AND reason = p_reason;
    IF FOUND THEN RETURN refund_id; END IF;
    IF payment.status <> 'captured' OR item.order_id <> payment.order_id THEN
        RAISE EXCEPTION 'Подтверждённое списание по позиции не найдено' USING ERRCODE = '23514';
    END IF;
    SELECT coalesce(sum(amount), 0) INTO item_refunded FROM refunds WHERE order_item_id = p_item;
    SELECT coalesce(sum(amount), 0) INTO payment_refunded FROM refunds WHERE payment_id = p_payment;
    IF p_amount <= 0 OR item_refunded + p_amount > item.price - item.discount
       OR payment_refunded + p_amount > payment.amount THEN
        RAISE EXCEPTION 'Сумма возврата превышает оплаченный остаток' USING ERRCODE = '23514';
    END IF;
    INSERT INTO refunds (order_item_id, payment_id, order_id, reason, rate, amount)
    VALUES (p_item, p_payment, item.order_id, p_reason, p_rate, p_amount) RETURNING id INTO refund_id;
    RETURN refund_id;
END $$;

CREATE FUNCTION record_capture(p_payment_id integer, p_succeeded boolean) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    purchase orders%ROWTYPE;
    attempt payments%ROWTYPE;
    item record;
BEGIN
    SELECT * INTO STRICT attempt FROM payments WHERE id = p_payment_id;
    PERFORM e.id FROM events e WHERE e.id IN (
        SELECT loc.event_id FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
        WHERE i.order_id = attempt.order_id
    ) ORDER BY e.id FOR SHARE;
    SELECT * INTO STRICT purchase FROM orders WHERE id = attempt.order_id FOR UPDATE;
    SELECT * INTO STRICT attempt FROM payments WHERE id = p_payment_id FOR UPDATE;
    IF attempt.status NOT IN ('accepted', 'voiding') THEN RETURN; END IF;
    IF NOT p_succeeded THEN
        UPDATE payments SET status = 'cancelled' WHERE id = p_payment_id;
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

    UPDATE payments SET status = 'captured', captured_at = clock_timestamp() WHERE id = p_payment_id;
    UPDATE orders SET status = 'paid' WHERE id = purchase.id;
    FOR item IN
        SELECT i.id, i.status, i.price - i.discount AS amount, e.status AS event_status, e.starts_at
        FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
        JOIN events e ON e.id = loc.event_id WHERE i.order_id = purchase.id
        ORDER BY i.id FOR UPDATE OF i
    LOOP
        IF attempt.status = 'accepted' AND purchase.status = 'paying' AND item.status = 'held'
           AND item.event_status = 'published' AND item.starts_at > clock_timestamp() THEN
            UPDATE order_items SET status = 'sold' WHERE id = item.id;
            INSERT INTO tickets (id) VALUES (item.id);
        ELSE
            UPDATE order_items SET status = 'cancelled' WHERE id = item.id;
            PERFORM register_refund(item.id, p_payment_id,
                CASE WHEN item.event_status = 'cancelled' THEN 'event_cancelled' ELSE 'unavailable_after_payment' END,
                100, item.amount);
        END IF;
    END LOOP;
END $$;

CREATE FUNCTION request_refund(p_ticket_id integer, p_user_id integer) RETURNS integer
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
    SELECT i.* INTO item FROM order_items i JOIN orders o ON o.id = i.order_id
    JOIN tickets t ON t.id = i.id WHERE t.id = p_ticket_id AND o.user_id = p_user_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Билет не найден' USING ERRCODE = 'P0002'; END IF;
    SELECT e.* INTO STRICT event FROM events e JOIN v_order_item_locations loc ON loc.event_id = e.id
    WHERE loc.order_item_id = item.id FOR SHARE OF e;
    PERFORM 1 FROM orders WHERE id = item.order_id FOR UPDATE;
    SELECT id INTO payment_id FROM payments WHERE order_id = item.order_id AND status = 'captured' FOR UPDATE;
    SELECT * INTO STRICT issued FROM tickets WHERE id = p_ticket_id FOR UPDATE;
    IF event.status = 'cancelled' THEN
        SELECT id INTO refund_id FROM refunds WHERE order_item_id = item.id
        ORDER BY (reason = 'event_cancelled') DESC, id LIMIT 1;
        IF FOUND THEN RETURN refund_id; END IF;
        RAISE EXCEPTION 'Возврат по отмене мероприятия обрабатывается автоматически' USING ERRCODE = '23514';
    END IF;
    SELECT id INTO refund_id FROM refunds WHERE order_item_id = item.id AND reason = 'customer_request';
    IF FOUND THEN RETURN refund_id; END IF;
    IF issued.status <> 'active' OR payment_id IS NULL THEN
        RAISE EXCEPTION 'Билет нельзя сдать' USING ERRCODE = '23514';
    END IF;
    notice := event.starts_at - clock_timestamp();
    rate := CASE WHEN notice >= interval '240 hours' THEN 100
                 WHEN notice >= interval '120 hours' THEN 50
                 WHEN notice >= interval '72 hours' THEN 30 ELSE 0 END;
    IF rate = 0 THEN
        RAISE EXCEPTION 'До начала осталось меньше 72 часов' USING ERRCODE = '23514';
    END IF;
    refund_id := register_refund(item.id, payment_id, 'customer_request', rate,
                                 round((item.price - item.discount) * rate / 100, 2));
    UPDATE tickets SET status = 'void' WHERE id = p_ticket_id;
    UPDATE order_items SET status = 'returned' WHERE id = item.id;
    RETURN refund_id;
END $$;

CREATE FUNCTION cancel_event(p_event_id integer, p_user_id integer, p_reason text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    event events%ROWTYPE;
BEGIN
    SELECT e.* INTO event FROM events e WHERE e.id = p_event_id AND EXISTS (
        SELECT 1 FROM event_organizers eo JOIN organizer_members om USING (organizer_id)
        WHERE eo.event_id = e.id AND om.user_id = p_user_id
    ) FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Мероприятие не найдено' USING ERRCODE = 'P0002'; END IF;
    IF event.status = 'cancelled' THEN RETURN; END IF;
    IF event.status <> 'published' THEN
        RAISE EXCEPTION 'Можно отменить опубликованное мероприятие' USING ERRCODE = '23514';
    END IF;
    UPDATE events SET status = 'cancelled' WHERE id = p_event_id;
    INSERT INTO event_cancellations (event_id, reason) VALUES (p_event_id, p_reason);
END $$;

CREATE FUNCTION process_cancellation(p_event_id integer) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    item record;
    remainder numeric;
BEGIN
    PERFORM 1 FROM events WHERE id = p_event_id FOR UPDATE;
    PERFORM 1 FROM event_cancellations WHERE event_id = p_event_id AND processed_at IS NULL FOR UPDATE;
    IF NOT FOUND THEN RETURN; END IF;

    PERFORM o.id FROM orders o WHERE o.id IN (
        SELECT i.order_id FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
        WHERE loc.event_id = p_event_id
    ) ORDER BY o.id FOR UPDATE;

    WITH no_charge AS (
        UPDATE orders o SET status = 'cancelled'
        WHERE o.status = 'held' AND EXISTS (
            SELECT 1 FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
            WHERE i.order_id = o.id AND i.status = 'held' AND loc.event_id = p_event_id
        ) RETURNING id
    )
    UPDATE order_items i SET status = 'cancelled' FROM no_charge o WHERE i.order_id = o.id AND i.status = 'held';

    FOR item IN
        SELECT i.id, i.price - i.discount AS amount, p.id AS payment_id
        FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
        JOIN payments p ON p.order_id = i.order_id AND p.status = 'captured'
        WHERE loc.event_id = p_event_id ORDER BY p.id, i.id FOR UPDATE OF p, i
    LOOP
        UPDATE tickets SET status = 'void' WHERE id = item.id AND status = 'active';
        IF FOUND THEN UPDATE order_items SET status = 'returned' WHERE id = item.id; END IF;
        SELECT item.amount - coalesce(sum(amount), 0) INTO remainder FROM refunds WHERE order_item_id = item.id;
        IF remainder > 0 THEN
            PERFORM register_refund(item.id, item.payment_id, 'event_cancelled', 100, remainder);
        END IF;
    END LOOP;
    UPDATE event_cancellations SET processed_at = clock_timestamp() WHERE event_id = p_event_id;
END $$;

INSERT INTO schema_migrations (version) VALUES (4);

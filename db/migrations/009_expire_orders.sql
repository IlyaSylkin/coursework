-- FOR NO KEY UPDATE позволяет параллельно проверять внешние ключи, ссылающиеся на заказ.
-- Освобождает места в просроченных заказах и возвращает число снятых броней.
CREATE OR REPLACE FUNCTION expire_orders(p_limit integer DEFAULT 100) RETURNS integer
LANGUAGE sql AS $$
    -- 1. Берём просроченные брони. Заказы в paying ждут результата списания.
    WITH due AS (
        SELECT id
        FROM orders
        WHERE status = 'held' AND held_until <= statement_timestamp()
        ORDER BY held_until, id
        LIMIT greatest(p_limit, 0)
        -- Если обработчик оплаты уже заблокировал заказ, проверим его в следующий раз.
        FOR NO KEY UPDATE SKIP LOCKED
    ), expired AS (
        -- 2. Передаём дальше только номера заказов, которым сняли бронь.
        UPDATE orders o
        SET status = 'expired'
        FROM due
        WHERE o.id = due.id
        RETURNING o.id
    ), positions AS (
        -- 3. Освобождаем места. Позиции expired выходят из индекса занятых мест.
        UPDATE order_items i
        SET status = 'expired'
        FROM expired e
        WHERE i.order_id = e.id AND i.status = 'held'
    )
    SELECT count(*)::integer FROM expired;
$$;

INSERT INTO schema_migrations (version) VALUES (9);

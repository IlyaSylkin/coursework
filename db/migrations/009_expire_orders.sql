-- Меняем только статус заказа. Проверки внешних ключей могут идти параллельно.
CREATE OR REPLACE FUNCTION expire_orders(p_limit integer DEFAULT 100) RETURNS integer
LANGUAGE sql AS $$
    WITH due AS (
        SELECT id
        FROM orders
        WHERE status = 'held' AND held_until <= statement_timestamp()
        ORDER BY held_until, id
        LIMIT greatest(p_limit, 0)
        FOR NO KEY UPDATE SKIP LOCKED
    ), expired AS (
        UPDATE orders o
        SET status = 'expired'
        FROM due
        WHERE o.id = due.id
        RETURNING o.id
    ), positions AS (
        UPDATE order_items i
        SET status = 'expired'
        FROM expired e
        WHERE i.order_id = e.id AND i.status = 'held'
    )
    SELECT count(*)::integer FROM expired;
$$;

INSERT INTO schema_migrations (version) VALUES (9);

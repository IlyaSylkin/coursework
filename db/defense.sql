-- Показать один заказ в согласованном снимке, даже если в это время работает обработчик.
-- psql -v order_id=42 -f /database/defense.sql
\set ON_ERROR_STOP on
\pset pager off
\pset null '—'
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;

\echo 1. Заказ, позиции и выданные билеты
SELECT o.id AS order_id, o.status AS order_status, i.id AS item_id,
       loc.event_id, i.event_seat_id AS seat, i.status AS item_status,
       i.price - i.discount AS amount, t.id AS ticket_id, t.status AS ticket_status
FROM orders o
JOIN order_items i ON i.order_id = o.id
JOIN v_order_item_locations loc ON loc.order_item_id = i.id
LEFT JOIN tickets t ON t.id = i.id
WHERE o.id = :'order_id'::integer
ORDER BY i.id;

\echo 2. Списание и возвраты по каждому платежу
WITH returned AS (
    SELECT payment_id,
           sum(amount) FILTER (WHERE status = 'pending') AS pending,
           sum(amount) FILTER (WHERE status = 'done') AS done
    FROM refunds
    WHERE order_id = :'order_id'::integer
    GROUP BY payment_id
)
SELECT p.id AS payment_id, p.provider, p.provider_txn_id, p.status, p.next_check_at,
       p.cancellation_reason, p.review_reason,
       EXISTS (SELECT FROM payment_operations op
               WHERE op.payment_id = p.id AND op.action = 'capture') AS capture_requested,
       CASE WHEN p.status = 'succeeded' THEN p.amount ELSE 0 END AS charged,
       coalesce(r.pending, 0) AS pending, coalesce(r.done, 0) AS returned,
       CASE WHEN p.status = 'succeeded' THEN p.amount ELSE 0 END - coalesce(r.done, 0) AS net
FROM payments p
LEFT JOIN returned r ON r.payment_id = p.id
WHERE p.order_id = :'order_id'::integer
ORDER BY p.id;

\echo 3. Отправки по операциям одного платежа
SELECT op.payment_id, op.action, op.status, left(op.idempotency_key::text, 8) AS key_prefix,
       op.created_at, op.send_count,
       op.first_sent_at, op.last_sent_at, op.next_action_at, op.failure_reason
FROM payment_operations op
JOIN payments p ON p.id = op.payment_id
WHERE p.order_id = :'order_id'::integer
ORDER BY p.id, op.created_at, op.action;

\echo 4. Обязательства и отдельные попытки
SELECT r.id AS refund_id, r.order_item_id AS item_id, r.reason, r.amount,
       r.status AS refund_status, a.id AS attempt_id, a.status AS attempt_status, a.send_count
FROM refunds r
LEFT JOIN refund_attempts a ON a.refund_id = r.id
WHERE r.order_id = :'order_id'::integer
ORDER BY r.id, a.id;

\echo 5. Аудит заказа и связанных мероприятий
SELECT a.id, a.entity, a.entity_id, a.operation,
       a.old_data ->> 'status' AS previous, a.new_data ->> 'status' AS current_status,
       a.actor_user_id
FROM audit_log a
WHERE (a.entity = 'orders' AND a.entity_id = :'order_id'::integer)
   OR (a.entity = 'events' AND a.entity_id IN (
       SELECT loc.event_id
       FROM order_items i
       JOIN v_order_item_locations loc ON loc.order_item_id = i.id
       WHERE i.order_id = :'order_id'::integer
   ))
ORDER BY a.id;

COMMIT;

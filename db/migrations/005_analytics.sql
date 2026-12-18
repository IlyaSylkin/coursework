-- Остатки для менеджера, включая зоны, где пока никто не покупал билеты.
CREATE VIEW report_inventory AS
SELECT z.event_id, z.id AS zone_id, z.name AS zone, z.price,
       count(s.id) AS capacity,
       count(i.id) FILTER (WHERE i.status = 'held') AS held,
       count(i.id) FILTER (WHERE i.status = 'sold') AS sold,
       count(s.id) - count(i.id) AS available
FROM event_zones z LEFT JOIN event_seats s ON s.event_zone_id = z.id
LEFT JOIN order_items i ON i.event_seat_id = s.id AND i.status IN ('held', 'sold')
GROUP BY z.id;

-- Покупательский реестр по конкретному событию, без дублирования нескольких возвратов.
CREATE VIEW report_ticket_register AS
SELECT loc.event_id, r.*
FROM v_ticket_register r JOIN v_order_item_locations loc ON loc.order_item_id = r.ticket_id;

-- События с открытыми продажами, у которых выкупили меньше пятой части мест.
CREATE VIEW report_slow_sales AS
SELECT e.id AS event_id, e.name, e.starts_at,
       sum(i.capacity) AS capacity, sum(i.sold) AS sold,
       round(100 * sum(i.sold) / nullif(sum(i.capacity), 0), 2) AS sold_percent
FROM events e JOIN report_inventory i ON i.event_id = e.id
WHERE e.status = 'published' AND now() >= e.sales_start AND now() < e.sales_end
GROUP BY e.id
HAVING sum(i.capacity) > 0 AND 5 * sum(i.sold) < sum(i.capacity);

-- Открытые денежные обязательства и состояние последней попытки провайдера.
CREATE VIEW report_refund_backlog AS
SELECT loc.event_id, r.id AS refund_id, r.order_item_id, r.requested_at, r.amount, r.reason,
       coalesce(a.status, 'new') AS attempt_status, a.failure_reason
FROM refunds r JOIN v_order_item_locations loc ON loc.order_item_id = r.order_item_id
LEFT JOIN LATERAL (
    -- При отсутствии попыток LEFT JOIN сохраняет обязательство со статусом new в отчёте.
    SELECT status, failure_reason FROM refund_attempts WHERE refund_id = r.id ORDER BY id DESC LIMIT 1
) a ON true
WHERE r.status = 'pending';

-- Сводка организатора по календарным месяцам, включая нулевые месяцы между движениями.
CREATE VIEW report_monthly_turnover AS
WITH movement_months AS (
    SELECT eo.organizer_id, date_trunc('month', m.booked_at AT TIME ZONE 'Europe/Moscow')::date AS month,
           sum(m.amount) FILTER (WHERE m.amount > 0) AS charged,
           -sum(m.amount) FILTER (WHERE m.amount < 0) AS refunded,
           sum(m.amount) AS net
    FROM v_event_movements m JOIN event_organizers eo ON eo.event_id = m.event_id
    GROUP BY eo.organizer_id, month
), boundaries AS (
    SELECT organizer_id, min(month)::timestamp AS first_month, max(month)::timestamp AS last_month
    FROM movement_months GROUP BY organizer_id
), calendar AS (
    -- Заполняем пропуски, чтобы LAG сравнивал соседние календарные месяцы.
    SELECT b.organizer_id, gs.month::date AS month FROM boundaries b
    CROSS JOIN LATERAL generate_series(b.first_month, b.last_month, interval '1 month') gs(month)
), totals AS (
    SELECT c.organizer_id, c.month, coalesce(m.charged, 0) AS charged,
           coalesce(m.refunded, 0) AS refunded, coalesce(m.net, 0) AS net
    FROM calendar c LEFT JOIN movement_months m USING (organizer_id, month)
)
SELECT organizer_id, month, charged, refunded, net,
       net - lag(net) OVER (PARTITION BY organizer_id ORDER BY month) AS change_from_previous_month,
       sum(net) OVER (PARTITION BY organizer_id ORDER BY month ROWS UNBOUNDED PRECEDING) AS cumulative_net
FROM totals;

-- Выручка по зонам. Сначала считаем позиции и возвраты отдельно от вместимости.
CREATE VIEW report_zone_performance AS
WITH return_by_item AS (
    SELECT order_item_id, sum(amount) AS returned FROM refunds WHERE status = 'done' GROUP BY order_item_id
), zone_sales AS (
    SELECT loc.event_zone_id, count(*) AS paid_positions, sum(i.price - i.discount) AS charged,
           sum(coalesce(r.returned, 0)) AS refunded
    FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
    LEFT JOIN return_by_item r ON r.order_item_id = i.id
    WHERE EXISTS (SELECT 1 FROM payments p WHERE p.order_id = i.order_id AND p.status = 'captured')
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

-- Состояния заказов со стороны события. Один заказ может попасть в отчёты нескольких событий.
CREATE VIEW report_order_funnel AS
WITH scoped_orders AS (
    SELECT DISTINCT loc.event_id, i.order_id
    FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
)
SELECT e.id AS event_id, e.name, count(o.id) AS total_orders,
       count(o.id) FILTER (WHERE o.status = 'held') AS held,
       count(o.id) FILTER (WHERE o.status = 'paying') AS paying,
       count(o.id) FILTER (WHERE o.status = 'paid') AS paid,
       count(o.id) FILTER (WHERE o.status IN ('cancelled', 'expired')) AS closed_unpaid
FROM events e LEFT JOIN scoped_orders s ON s.event_id = e.id
LEFT JOIN orders o ON o.id = s.order_id GROUP BY e.id;

-- По каждой причине разделяем подтверждённые выплаты и суммы, которые ещё предстоит вернуть.
CREATE VIEW report_refund_reasons AS
SELECT loc.event_id, r.reason, count(*) AS total_requests,
       count(*) FILTER (WHERE r.status = 'done') AS confirmed_requests,
       coalesce(sum(r.amount) FILTER (WHERE r.status = 'done'), 0) AS returned,
       coalesce(sum(r.amount) FILTER (WHERE r.status = 'pending'), 0) AS outstanding,
       round(avg(extract(epoch FROM r.completed_at - r.requested_at) / 3600), 2) AS avg_confirmation_hours
FROM refunds r JOIN v_order_item_locations loc ON loc.order_item_id = r.order_item_id
GROUP BY loc.event_id, r.reason;

-- Поиск редких просроченных выплат и чтение подтверждённых списаний за узкий период.
CREATE INDEX refunds_pending_age_idx ON refunds (requested_at, id) WHERE status = 'pending';
CREATE INDEX payments_captured_date_idx ON payments (captured_at, order_id) WHERE status = 'captured';
CREATE INDEX refund_attempts_refund_recent_idx ON refund_attempts (refund_id, id DESC);

INSERT INTO schema_migrations (version) VALUES (5);

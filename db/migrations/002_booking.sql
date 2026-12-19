CREATE VIEW v_order_item_locations AS
SELECT i.id AS order_item_id, z.event_id, z.id AS event_zone_id, z.name AS zone, s.row_no, s.seat_no
FROM order_items i
JOIN event_seats s ON s.id = i.event_seat_id
JOIN event_zones z ON z.id = s.event_zone_id;

-- Показываем доступность на момент чтения. При бронировании место защищает уникальный индекс.
CREATE VIEW v_event_seating AS
SELECT z.event_id, z.name AS zone, z.price, s.id AS event_seat_id, s.row_no, s.seat_no,
       NOT EXISTS (
           SELECT 1 FROM order_items i WHERE i.event_seat_id = s.id AND i.status IN ('held', 'sold')
       ) AS available
FROM event_zones z JOIN event_seats s ON s.event_zone_id = z.id;

-- Публикует черновик после проверки прав организатора, рассадки, цен и расписания площадки.
CREATE FUNCTION publish_event(p_event_id integer, p_user_id integer) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    draft events%ROWTYPE;
BEGIN
    -- 1. Проверяем права организатора и блокируем событие на время публикации.
    SELECT e.* INTO draft FROM events e
    WHERE e.id = p_event_id AND EXISTS (
        SELECT 1 FROM event_organizers eo
        JOIN organizer_members om ON om.organizer_id = eo.organizer_id
        WHERE eo.event_id = e.id AND om.user_id = p_user_id
    ) FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Мероприятие не найдено' USING ERRCODE = 'P0002';
    ELSIF draft.status = 'published' THEN
        RETURN;
    ELSIF draft.status <> 'draft' OR draft.sales_end <= clock_timestamp() THEN
        RAISE EXCEPTION 'Мероприятие нельзя опубликовать' USING ERRCODE = '23514';
    END IF;

    -- 2. Проверяем наличие мест и минимальную цену во всех зонах.
    IF NOT EXISTS (
        SELECT 1 FROM event_zones z JOIN event_seats s ON s.event_zone_id = z.id
        WHERE z.event_id = p_event_id
    ) OR EXISTS (
        SELECT 1 FROM event_zones z WHERE z.event_id = p_event_id AND z.price < 1
    ) THEN
        RAISE EXCEPTION 'Для публикации нужны места с ценой от 1 ₽' USING ERRCODE = '23514';
    END IF;

    -- 3. По очереди проверяем расписание для всех публикаций на одной площадке.
    PERFORM 1 FROM venues WHERE id = draft.venue_id FOR NO KEY UPDATE;
    IF EXISTS (
        SELECT 1 FROM events e WHERE e.venue_id = draft.venue_id AND e.id <> p_event_id
            AND e.status = 'published'
            AND e.starts_at < draft.ends_at AND draft.starts_at < e.ends_at
    ) THEN
        RAISE EXCEPTION 'На площадке уже есть мероприятие на это время' USING ERRCODE = '23505';
    END IF;
    UPDATE events SET status = 'published' WHERE id = p_event_id;
END $$;

-- Бронирует все выбранные места на 15 минут, распределяет скидку по позициям и возвращает ID заказа.
CREATE FUNCTION book_order(p_user_id integer, p_seats integer[], p_promo_code text DEFAULT NULL)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
    booked_at timestamptz;
    subtotal numeric;
    discount_total numeric := 0;
    promo promo_codes%ROWTYPE;
    purchase_id integer;
    buyer users%ROWTYPE;
BEGIN
    -- 1. Принимаем от 1 до 20 мест без повторов.
    IF p_seats IS NULL OR cardinality(p_seats) NOT BETWEEN 1 AND 20 OR cardinality(p_seats) <> (
        SELECT count(DISTINCT seat) FROM unnest(p_seats) AS seat
    ) THEN
        RAISE EXCEPTION 'Выберите от 1 до 20 разных мест' USING ERRCODE = '23514';
    END IF;

    SELECT * INTO STRICT buyer FROM users WHERE id = p_user_id;

    -- 2. FOR SHARE допускает параллельные брони и задерживает отмену события до конца транзакции.
    PERFORM e.id FROM events e
    WHERE e.id IN (
        SELECT z.event_id FROM event_seats s JOIN event_zones z ON z.id = s.event_zone_id
        WHERE s.id = ANY(p_seats)
    ) ORDER BY e.id FOR SHARE;
    booked_at := clock_timestamp();

    -- 3. Проверяем окно продаж для каждого места. Если хотя бы одно не подходит, отклоняем весь набор.
    SELECT sum(z.price) INTO subtotal
    FROM event_seats s JOIN event_zones z ON z.id = s.event_zone_id
    JOIN events e ON e.id = z.event_id
    WHERE s.id = ANY(p_seats) AND e.status = 'published'
        AND e.sales_start <= booked_at AND booked_at < e.sales_end
    HAVING count(*) = cardinality(p_seats) AND min(z.price) >= 1;
    IF subtotal IS NULL THEN
        RAISE EXCEPTION 'Одно из мест не выставлено на продажу' USING ERRCODE = '23514';
    END IF;

    -- 4. Проверяем срок промокода по московской дате и считаем скидку на весь заказ.
    IF p_promo_code IS NOT NULL THEN
        SELECT * INTO promo FROM promo_codes
        WHERE code = upper(btrim(p_promo_code))
          AND (booked_at AT TIME ZONE 'Europe/Moscow')::date BETWEEN valid_from AND valid_to;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Промокод недействителен' USING ERRCODE = '23514';
        END IF;
        discount_total := CASE promo.discount_type
            WHEN 'percent' THEN round(subtotal * promo.discount_value / 100, 2)
            ELSE least(subtotal, promo.discount_value)
        END;
    END IF;

    -- 5. Создаём заказ на 15 минут. Билеты появятся после подтверждения списания.
    INSERT INTO orders (user_id, promo_code_id, contact_email, created_at, held_until)
    VALUES (buyer.id, promo.id, buyer.email, booked_at, booked_at + interval '15 minutes')
    RETURNING id INTO purchase_id;

    -- 6. Разность округлённых накопленных скидок сохраняет общую сумму до копейки.
    WITH priced AS (
        SELECT s.id, z.price, sum(z.price) OVER (ORDER BY s.id) AS running_price
        FROM event_seats s JOIN event_zones z ON z.id = s.event_zone_id
        WHERE s.id = ANY(p_seats)
    )
    -- 7. Здесь uq_occupied_event_seat разрешает спор за место. Конфликт откатывает весь заказ.
    INSERT INTO order_items (order_id, event_seat_id, holder_first_name, holder_last_name, price, discount)
    SELECT purchase_id, id, buyer.first_name, buyer.last_name, price,
           round(discount_total * running_price / subtotal, 2)
               - round(discount_total * (running_price - price) / subtotal, 2)
    FROM priced ORDER BY id;
    RETURN purchase_id;
END $$;

-- Первая версия снятия брони. В 009 блокировка ослаблена до FOR NO KEY UPDATE.
-- Освобождает места в просроченных заказах и возвращает число снятых броней.
CREATE FUNCTION expire_orders(p_limit integer DEFAULT 100) RETURNS integer
LANGUAGE sql AS $$
    WITH due AS (
        SELECT id FROM orders WHERE status = 'held' AND held_until <= statement_timestamp()
        ORDER BY held_until, id LIMIT greatest(p_limit, 0) FOR UPDATE SKIP LOCKED
    ), expired AS (
        UPDATE orders o SET status = 'expired' FROM due WHERE o.id = due.id RETURNING o.id
    ), positions AS (
        UPDATE order_items i SET status = 'expired' FROM expired e
        WHERE i.order_id = e.id AND i.status = 'held'
    )
    SELECT count(*)::integer FROM expired;
$$;

-- Списание увеличивает выручку, подтверждённый возврат уменьшает её в день выплаты.
CREATE VIEW v_event_movements AS
SELECT loc.event_id, p.captured_at AS booked_at, i.price - i.discount AS amount
FROM payments p
JOIN order_items i ON i.order_id = p.order_id
JOIN v_order_item_locations loc ON loc.order_item_id = i.id
WHERE p.status = 'captured'
UNION ALL
SELECT loc.event_id, r.completed_at, -r.amount
FROM refunds r JOIN v_order_item_locations loc ON loc.order_item_id = r.order_item_id
WHERE r.status = 'done';

-- Суммируем выплаты до соединения с билетами, чтобы доплата не дублировала строку билета.
CREATE VIEW v_ticket_register AS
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
LEFT JOIN payments p ON p.order_id = o.id AND p.status = 'captured'
LEFT JOIN returned r ON r.order_item_id = i.id;

CREATE VIEW v_event_ranking AS
SELECT e.venue_id, e.id AS event_id, e.name, coalesce(sum(m.amount), 0) AS net_revenue,
       dense_rank() OVER (PARTITION BY e.venue_id ORDER BY coalesce(sum(m.amount), 0) DESC) AS place
FROM events e LEFT JOIN v_event_movements m ON m.event_id = e.id GROUP BY e.id;

CREATE MATERIALIZED VIEW mv_monthly_revenue AS
SELECT e.venue_id, e.id AS event_id,
       date_trunc('month', m.booked_at AT TIME ZONE 'Europe/Moscow')::date AS month,
       sum(m.amount) AS net_revenue
FROM v_event_movements m JOIN events e ON e.id = m.event_id
GROUP BY e.venue_id, e.id, month;
-- Уникальная пара позволяет обновлять сводку через REFRESH MATERIALIZED VIEW CONCURRENTLY.
CREATE UNIQUE INDEX monthly_revenue_key ON mv_monthly_revenue (event_id, month);

INSERT INTO schema_migrations (version) VALUES (2);

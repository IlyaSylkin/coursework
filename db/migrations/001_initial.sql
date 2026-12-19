CREATE TABLE users (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    first_name varchar(100) NOT NULL,
    last_name varchar(100) NOT NULL,
    email varchar(100) NOT NULL UNIQUE CHECK (email = lower(email) AND email LIKE '%_@_%._%'),
    password_hash text
);

CREATE TABLE organizers (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name varchar(200) NOT NULL,
    inn varchar(12) NOT NULL UNIQUE CHECK (inn ~ '^([0-9]{10}|[0-9]{12})$'),
    email varchar(100) CHECK (email LIKE '%_@_%._%')
);

CREATE TABLE organizer_members (
    organizer_id integer REFERENCES organizers (id) ON DELETE CASCADE,
    user_id integer REFERENCES users (id) ON DELETE CASCADE,
    PRIMARY KEY (organizer_id, user_id)
);

CREATE TABLE venues (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name varchar(100) NOT NULL,
    city varchar(100) NOT NULL,
    latitude numeric(9,6) NOT NULL CHECK (latitude BETWEEN -90 AND 90),
    longitude numeric(9,6) NOT NULL CHECK (longitude BETWEEN -180 AND 180)
);

-- Зоны и места площадки служат шаблоном при создании мероприятия.
CREATE TABLE venue_zones (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    venue_id integer NOT NULL REFERENCES venues (id) ON DELETE CASCADE,
    name varchar(100) NOT NULL,
    UNIQUE (venue_id, name)
);

CREATE TABLE seats (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    zone_id integer NOT NULL REFERENCES venue_zones (id) ON DELETE CASCADE,
    row_no integer CHECK (row_no > 0),
    seat_no integer NOT NULL CHECK (seat_no > 0),
    UNIQUE NULLS NOT DISTINCT (zone_id, row_no, seat_no)
);

CREATE TABLE events (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    venue_id integer NOT NULL REFERENCES venues (id) ON DELETE RESTRICT,
    name varchar(100) NOT NULL,
    description text,
    status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'published', 'cancelled', 'completed')),
    sales_start timestamptz NOT NULL,
    sales_end timestamptz NOT NULL,
    starts_at timestamptz NOT NULL,
    ends_at timestamptz NOT NULL,
    CHECK (sales_start < sales_end AND sales_end <= starts_at AND starts_at < ends_at)
);
CREATE INDEX events_afisha_idx ON events (starts_at, id) WHERE status = 'published';

CREATE TABLE event_organizers (
    event_id integer REFERENCES events (id) ON DELETE CASCADE,
    organizer_id integer REFERENCES organizers (id) ON DELETE RESTRICT,
    PRIMARY KEY (event_id, organizer_id)
);

-- У события своя рассадка. Правки шаблона не влияют на места в продаже.
CREATE TABLE event_zones (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    event_id integer NOT NULL REFERENCES events (id) ON DELETE CASCADE,
    name varchar(100) NOT NULL,
    price numeric(10,2) NOT NULL CHECK (price >= 1),
    UNIQUE (event_id, name)
);

CREATE TABLE event_seats (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    event_zone_id integer NOT NULL REFERENCES event_zones (id) ON DELETE CASCADE,
    row_no integer CHECK (row_no > 0),
    seat_no integer NOT NULL CHECK (seat_no > 0),
    UNIQUE NULLS NOT DISTINCT (event_zone_id, row_no, seat_no)
);

CREATE TABLE promo_codes (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    code varchar(20) NOT NULL UNIQUE CHECK (code = upper(code)),
    discount_type text NOT NULL CHECK (discount_type IN ('percent', 'fixed')),
    discount_value numeric(10,2) NOT NULL CHECK (discount_value > 0),
    valid_from date NOT NULL,
    valid_to date NOT NULL,
    CHECK (discount_type <> 'percent' OR discount_value <= 100),
    CHECK (valid_to >= valid_from)
);

CREATE TABLE orders (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id integer REFERENCES users (id) ON DELETE RESTRICT,
    promo_code_id integer REFERENCES promo_codes (id) ON DELETE RESTRICT,
    contact_phone varchar(20),
    contact_email varchar(100) CHECK (contact_email LIKE '%_@_%._%'),
    status text NOT NULL DEFAULT 'held' CHECK (status IN ('held', 'paying', 'paid', 'expired', 'cancelled')),
    created_at timestamptz NOT NULL DEFAULT now(),
    held_until timestamptz NOT NULL,
    CHECK (contact_phone IS NOT NULL OR contact_email IS NOT NULL),
    CHECK (held_until = created_at + interval '15 minutes')
);
-- Обработчик просроченных броней выбирает самые ранние сроки среди заказов в held.
CREATE INDEX orders_expiration_idx ON orders (held_until, id) WHERE status = 'held';
CREATE INDEX orders_user_idx ON orders (user_id, id);

CREATE TABLE order_items (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_id integer NOT NULL REFERENCES orders (id) ON DELETE RESTRICT,
    event_seat_id integer NOT NULL REFERENCES event_seats (id) ON DELETE RESTRICT,
    holder_first_name varchar(100) NOT NULL,
    holder_last_name varchar(100) NOT NULL,
    price numeric(10,2) NOT NULL,
    discount numeric(10,2) NOT NULL DEFAULT 0 CHECK (discount >= 0),
    status text NOT NULL DEFAULT 'held' CHECK (status IN ('held', 'sold', 'expired', 'cancelled', 'returned')),
    CHECK (price - discount >= 1),
    UNIQUE (id, status),
    UNIQUE (id, order_id),
    UNIQUE (order_id, event_seat_id)
);
-- Только одна позиция может удерживать место или продавать его. После возврата место доступно снова.
CREATE UNIQUE INDEX uq_occupied_event_seat ON order_items (event_seat_id) WHERE status IN ('held', 'sold');

CREATE TABLE tickets (
    id integer PRIMARY KEY,
    access_code uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
    status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'used', 'void')),
    item_status text GENERATED ALWAYS AS (
        CASE WHEN status = 'void' THEN 'returned' ELSE 'sold' END
    ) STORED NOT NULL,
    -- При возврате билет и позицию обновляем по очереди. Согласованность проверяем к COMMIT.
    FOREIGN KEY (id, item_status) REFERENCES order_items (id, status) DEFERRABLE INITIALLY DEFERRED
);

CREATE TABLE payments (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_id integer NOT NULL REFERENCES orders (id) ON DELETE RESTRICT,
    provider_txn_id text NOT NULL UNIQUE,
    status text NOT NULL CHECK (status IN ('accepted', 'captured', 'declined', 'cancelled')),
    amount numeric(14,2) NOT NULL CHECK (amount > 0),
    created_at timestamptz NOT NULL DEFAULT now(),
    captured_at timestamptz,
    capture_key uuid UNIQUE,
    capture_requested_at timestamptz,
    CHECK ((status = 'captured') = (captured_at IS NOT NULL)),
    CHECK (captured_at >= created_at),
    CHECK ((capture_key IS NULL) = (capture_requested_at IS NULL)),
    UNIQUE (id, order_id)
);
-- Повторять попытки оплаты можно, подтвердить списание по заказу можно только один раз.
CREATE UNIQUE INDEX one_capture_per_order ON payments (order_id) WHERE status = 'captured';

-- Первая версия допускала одно обязательство на позицию.
CREATE TABLE refunds (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_item_id integer NOT NULL UNIQUE,
    payment_id integer NOT NULL,
    order_id integer NOT NULL,
    requested_at timestamptz NOT NULL DEFAULT now(),
    completed_at timestamptz,
    rate smallint NOT NULL CHECK (rate IN (30, 50, 100)),
    amount numeric(10,2) NOT NULL CHECK (amount > 0),
    status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'done')),
    CHECK ((status = 'done') = (completed_at IS NOT NULL)),
    CHECK (completed_at >= requested_at),
    -- Общий order_id в двух внешних ключах связывает возврат с платежом того же заказа.
    FOREIGN KEY (order_item_id, order_id) REFERENCES order_items (id, order_id) ON DELETE RESTRICT,
    FOREIGN KEY (payment_id, order_id) REFERENCES payments (id, order_id) ON DELETE RESTRICT
);
CREATE INDEX refunds_payment_idx ON refunds (payment_id);

CREATE TABLE audit_log (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    entity text NOT NULL CHECK (entity IN ('events', 'orders')),
    entity_id integer NOT NULL,
    operation text NOT NULL CHECK (operation IN ('INSERT', 'UPDATE', 'DELETE')),
    changed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    actor_user_id integer,
    old_data jsonb,
    new_data jsonb
);
CREATE INDEX audit_log_entity_idx ON audit_log (entity, entity_id, id);

-- Триггер пишет в журнал с правами владельца функции. Приложению прямой доступ на запись не нужен.
-- Записывает в журнал автора операции и версии строки заказа или мероприятия до и после изменения.
CREATE FUNCTION audit_entity() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
    INSERT INTO public.audit_log (entity, entity_id, operation, actor_user_id, old_data, new_data)
    VALUES (
        TG_TABLE_NAME, coalesce(NEW.id, OLD.id), TG_OP,
        -- FastAPI задаёт ID на время транзакции. Для фоновых операций оставляем NULL.
        nullif(current_setting('app.actor_id', true), '')::integer,
        -- У вставки нет прежней версии строки, у удаления нет новой.
        CASE WHEN TG_OP <> 'INSERT' THEN to_jsonb(OLD) END,
        CASE WHEN TG_OP <> 'DELETE' THEN to_jsonb(NEW) END
    );
    RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION audit_entity() FROM PUBLIC;
CREATE TRIGGER audit_events AFTER INSERT OR UPDATE OR DELETE ON events
FOR EACH ROW EXECUTE FUNCTION audit_entity();
CREATE TRIGGER audit_orders AFTER INSERT OR UPDATE OR DELETE ON orders
FOR EACH ROW EXECUTE FUNCTION audit_entity();

-- Разрешает выдачу билета только для проданной позиции после полного списания по заказу.
CREATE FUNCTION check_ticket_issue() RETURNS trigger LANGUAGE plpgsql AS $$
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
        SELECT FROM payments WHERE order_id = purchase.id AND status = 'captured' AND amount = total
    ) THEN
        RAISE EXCEPTION 'Нет полного списания по заказу %', purchase.id USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER ticket_issue_after_payment BEFORE INSERT OR UPDATE OF id ON tickets
FOR EACH ROW EXECUTE FUNCTION check_ticket_issue();

CREATE TABLE schema_migrations (version integer PRIMARY KEY, applied_at timestamptz NOT NULL DEFAULT now());
INSERT INTO schema_migrations (version) VALUES (1);

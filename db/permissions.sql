\set ON_ERROR_STOP on
\getenv app_password COURSEWORK_APP_PASSWORD
SELECT NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'coursework_app') AS needs_role \gset
\if :needs_role
    CREATE ROLE coursework_app LOGIN PASSWORD :'app_password';
\endif

-- FastAPI подключается под отдельной ролью. Запись в журнал аудита выполняет триггер БД.
GRANT CONNECT ON DATABASE :"DBNAME" TO coursework_app;
GRANT USAGE ON SCHEMA public TO coursework_app;
GRANT SELECT ON users, organizers, organizer_members, venues, venue_zones, seats, events,
    event_organizers, event_zones, event_seats, promo_codes, orders, order_items,
    v_order_item_locations, v_event_seating TO coursework_app;
GRANT INSERT ON users, events, event_organizers, event_zones, event_seats, orders, order_items TO coursework_app;
GRANT UPDATE (status) ON orders, order_items TO coursework_app;
GRANT UPDATE (status) ON events TO coursework_app;
GRANT UPDATE (name) ON venues TO coursework_app;
GRANT USAGE ON SEQUENCE users_id_seq, events_id_seq, event_zones_id_seq, event_seats_id_seq,
    orders_id_seq, order_items_id_seq TO coursework_app;

-- Убираем общее право вызова функций и выдаём его прикладной роли явно.
REVOKE ALL ON FUNCTION publish_event(integer, integer), book_order(integer, integer[], text), expire_orders(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION publish_event(integer, integer), book_order(integer, integer[], text), expire_orders(integer) TO coursework_app;

GRANT SELECT, INSERT ON payments, refunds, refund_attempts, event_cancellations, tickets TO coursework_app;
-- Отзываем широкую выдачу предыдущих версий при обновлении существующей БД.
REVOKE UPDATE ON payments, refunds, refund_attempts, event_cancellations, tickets FROM coursework_app;
GRANT UPDATE (status, captured_at, provider_txn_id, confirmation_url, next_check_at, expires_at,
              cancellation_reason, review_reason)
    ON payments TO coursework_app;
GRANT SELECT, INSERT (payment_id, action) ON payment_operations TO coursework_app;
GRANT UPDATE (status, send_count, first_sent_at, last_sent_at, next_action_at, failure_reason)
    ON payment_operations TO coursework_app;
GRANT UPDATE (status, completed_at) ON refunds TO coursework_app;
GRANT UPDATE (status, provider_refund_id, failure_reason, first_sent_at, last_sent_at, send_count, next_action_at)
    ON refund_attempts TO coursework_app;
GRANT UPDATE (processed_at) ON event_cancellations TO coursework_app;
GRANT UPDATE (status) ON tickets TO coursework_app;
GRANT SELECT ON v_event_movements, v_ticket_register, v_event_ranking, mv_monthly_revenue TO coursework_app;
GRANT USAGE ON SEQUENCE payments_id_seq, refunds_id_seq, refund_attempts_id_seq TO coursework_app;
REVOKE ALL ON FUNCTION request_payment(integer, integer, text, text), record_authorization(integer, boolean),
    register_refund(integer, integer, text, integer, numeric), record_capture(integer, boolean),
    request_refund(integer, integer), cancel_event(integer, integer, text), process_cancellation(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION request_payment(integer, integer, text, text), record_authorization(integer, boolean),
    register_refund(integer, integer, text, integer, numeric), record_capture(integer, boolean),
    request_refund(integer, integer), cancel_event(integer, integer, text), process_cancellation(integer) TO coursework_app;

GRANT SELECT ON report_inventory, report_ticket_register, report_slow_sales, report_refund_backlog,
    report_monthly_turnover, report_zone_performance, report_order_funnel, report_refund_reasons TO coursework_app;

GRANT DELETE ON events, event_zones TO coursework_app;
GRANT UPDATE (venue_id, name, description, sales_start, sales_end, starts_at, ends_at) ON events TO coursework_app;
GRANT UPDATE (price) ON event_zones TO coursework_app;

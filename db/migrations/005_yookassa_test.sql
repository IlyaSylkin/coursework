ALTER TABLE payments
    ADD COLUMN provider text NOT NULL DEFAULT 'emulator'
        CHECK (provider IN ('emulator', 'yookassa_test', 'legacy')),
    ADD COLUMN external_payment_id text UNIQUE,
    ADD COLUMN confirmation_url text,
    ADD COLUMN return_url text,
    ADD COLUMN authorization_first_sent_at timestamptz,
    ADD COLUMN next_check_at timestamptz NOT NULL DEFAULT now(),
    ADD COLUMN provider_review_reason text,
    ADD CHECK (provider <> 'yookassa_test' OR return_url IS NOT NULL);

UPDATE payments SET provider = 'legacy' WHERE provider_txn_id NOT LIKE 'emulator-%';
CREATE INDEX payments_yoo_queue_idx ON payments (next_check_at, id)
    WHERE provider = 'yookassa_test' AND provider_review_reason IS NULL
        AND status IN ('created', 'accepted', 'voiding');

CREATE FUNCTION request_checkout(p_order_id integer, p_user_id integer, p_return_url text)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
    existing integer;
    payment_id integer;
BEGIN
    PERFORM 1 FROM orders WHERE id = p_order_id AND user_id = p_user_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Заказ не найден' USING ERRCODE = 'P0002'; END IF;
    SELECT id INTO existing FROM payments WHERE order_id = p_order_id
        AND status IN ('created', 'accepted', 'voiding', 'captured');
    IF FOUND THEN RETURN existing; END IF;
    payment_id := request_payment(p_order_id, p_user_id);
    UPDATE payments SET provider = 'yookassa_test', return_url = p_return_url WHERE id = payment_id;
    RETURN payment_id;
END $$;
REVOKE ALL ON FUNCTION request_checkout(integer, integer, text) FROM PUBLIC;

INSERT INTO schema_migrations (version) VALUES (5);

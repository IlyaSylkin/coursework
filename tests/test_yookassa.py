import unittest
import uuid
from datetime import datetime, timezone
from decimal import Decimal
from unittest.mock import patch

from app.yookassa import ProtocolError, TestCheckout


class TestCheckoutContract(unittest.TestCase):
    def setUp(self):
        self.checkout = TestCheckout("12345", "test_fixture_only", "https://example.test")
        self.payment = {
            "id": 11, "order_id": 4, "external_payment_id": None, "amount": Decimal("57.50"),
            "authorization_key": uuid.uuid4(), "capture_key": uuid.uuid4(), "status": "created",
            "return_url": "https://example.test/?order_id=4", "capture_requested_at": datetime.now(timezone.utc),
        }
        self.response = {"id": "fixture-payment-1", "status": "pending", "test": True,
                         "amount": {"value": "57.50", "currency": "RUB"},
                         "metadata": {"order_id": "4", "attempt_id": "11"}}

    def test_create_followed_by_capture(self):
        with patch.object(self.checkout, "request", return_value=self.response) as request:
            result = self.checkout.payment(self.payment)
            self.assertEqual(self.checkout.verify_payment(result, self.payment), "fixture-payment-1")
            kwargs = request.call_args.kwargs
            self.assertFalse(kwargs["payload"]["capture"])
            self.assertEqual(kwargs["payload"]["payment_method_data"], {"type": "bank_card"})
            self.assertEqual(kwargs["key"], self.payment["authorization_key"])
        known = dict(self.payment, external_payment_id="fixture-payment-1", status="accepted")
        with patch.object(self.checkout, "request", side_effect=[dict(self.response, status="waiting_for_capture"),
                                                                dict(self.response, status="succeeded")]) as request:
            result = self.checkout.payment(known)
            self.assertEqual(result["status"], "succeeded")
            self.assertEqual(request.call_args.args[0], "/payments/fixture-payment-1/capture")
            self.assertEqual(request.call_args.kwargs["key"], self.payment["capture_key"])

    def test_void_uses_separate_persistent_key(self):
        known = dict(self.payment, external_payment_id="fixture-payment-1", status="voiding")
        with patch.object(self.checkout, "request", side_effect=[dict(self.response, status="waiting_for_capture"),
                                                                dict(self.response, status="canceled")]) as request:
            self.checkout.payment(known)
            self.assertEqual(request.call_args.args[0], "/payments/fixture-payment-1/cancel")
            self.assertEqual(request.call_args.kwargs["key"], uuid.uuid5(self.payment["authorization_key"], "cancel"))

    def test_refund_uses_test_payment_and_polls_after_external_id(self):
        refund = {"provider_refund_id": None, "external_payment_id": "fixture-payment-1",
                  "payment_amount": Decimal("57.50"), "amount": Decimal("10.00"), "idempotency_key": uuid.uuid4()}
        response = {"id": "fixture-refund-1", "payment_id": "fixture-payment-1", "status": "pending",
                    "amount": {"value": "10.00", "currency": "RUB"}}
        with patch.object(self.checkout, "request", side_effect=[dict(self.response, status="succeeded"), response]) as request:
            self.assertEqual(self.checkout.refund(refund)["status"], "pending")
            self.assertEqual(request.call_args.args[0], "/refunds")
            self.assertEqual(request.call_args.kwargs["key"], refund["idempotency_key"])
        with patch.object(self.checkout, "request", return_value=dict(response, status="succeeded")) as request:
            result = self.checkout.refund(dict(refund, provider_refund_id="fixture-refund-1"))
            self.assertEqual(result["status"], "succeeded")
            request.assert_called_once_with("/refunds/fixture-refund-1")

    def test_live_credentials_and_mismatched_response_rejected(self):
        with self.assertRaises(RuntimeError):
            TestCheckout("12345", "live_fixture_only", "https://example.test")
        with self.assertRaises(ProtocolError):
            self.checkout.verify_payment(dict(self.response, test=False), self.payment)
        with self.assertRaises(ProtocolError):
            self.checkout.verify_payment(dict(self.response, amount={"value": "0.01", "currency": "RUB"}), self.payment)
        with self.assertRaises(ProtocolError):
            self.checkout.confirmation_url({"confirmation": {"confirmation_url": "https://yookassa.ru.example.net/pay"}})


class TestCheckoutDatabase(unittest.TestCase):
    def test_browser_payment_lifecycle_with_provider_responses(self):
        from os import environ

        from psycopg.rows import dict_row
        from psycopg_pool import ConnectionPool

        from app.money import process_refunds
        from app.yookassa import poll_payments

        dsn = environ.get("COURSEWORK_TEST_DSN")
        if not dsn:
            self.skipTest("Нужна отдельная тестовая БД")
        checkout = TestCheckout("12345", "test_fixture_only", "https://example.test")
        payment_external = f"payment-{uuid.uuid4()}"
        refund_external = f"refund-{uuid.uuid4()}"
        with ConnectionPool(dsn, kwargs={"row_factory": dict_row}, min_size=1, max_size=2) as pool:
            with pool.connection() as db:
                user = db.execute("INSERT INTO users (first_name, last_name, email) VALUES ('Тест', 'Оплата', %s) RETURNING id",
                                  (f"yoo-{uuid.uuid4().hex}@example.test",)).fetchone()["id"]
                venue = db.execute("INSERT INTO venues (name, city, latitude, longitude) VALUES ('Тест', 'Москва', 0, 0) RETURNING id").fetchone()["id"]
                event = db.execute("""
                    INSERT INTO events (venue_id, name, status, sales_start, sales_end, starts_at, ends_at)
                    VALUES (%s, 'ЮKassa', 'draft', now() - interval '1 day', now() + interval '1 day',
                            now() + interval '8 days', now() + interval '8 days 2 hours') RETURNING id
                    """, (venue,)).fetchone()["id"]
                zone = db.execute("INSERT INTO event_zones (event_id, name, price) VALUES (%s, 'Партер', 100) RETURNING id", (event,)).fetchone()["id"]
                seat = db.execute("INSERT INTO event_seats (event_zone_id, row_no, seat_no) VALUES (%s, 1, 1) RETURNING id", (zone,)).fetchone()["id"]
                db.execute("UPDATE events SET status = 'published' WHERE id = %s", (event,))
                order = db.execute("SELECT book_order(%s, ARRAY[%s]) AS id", (user, seat)).fetchone()["id"]
                payment = db.execute("SELECT request_checkout(%s, %s, %s) AS id", (order, user, checkout.return_url(order))).fetchone()["id"]
            data = {"id": payment_external, "test": True, "amount": {"value": "100.00", "currency": "RUB"},
                    "metadata": {"order_id": str(order), "attempt_id": str(payment)}}
            with patch.object(checkout, "request", return_value=dict(data, status="pending", confirmation={
                "confirmation_url": "https://yoomoney.ru/checkout/example"
            })):
                poll_payments(pool, checkout)
            with pool.connection() as db:
                row = db.execute("SELECT status, confirmation_url FROM payments WHERE id = %s", (payment,)).fetchone()
                self.assertEqual(row, {"status": "created", "confirmation_url": "https://yoomoney.ru/checkout/example"})
                self.assertIsNone(db.execute("SELECT t.id FROM tickets t JOIN order_items i ON i.id = t.id WHERE i.order_id = %s", (order,)).fetchone())
                db.execute("UPDATE payments SET next_check_at = now() WHERE id = %s", (payment,))
            with patch.object(checkout, "request", return_value=dict(data, status="waiting_for_capture")):
                poll_payments(pool, checkout)
            with pool.connection() as db:
                paying = db.execute("SELECT status FROM orders WHERE id = %s", (order,)).fetchone()["status"]
                self.assertEqual(paying, "paying")
                db.execute("UPDATE payments SET next_check_at = now() WHERE id = %s", (payment,))
            with patch.object(checkout, "request", side_effect=[dict(data, status="waiting_for_capture"), dict(data, status="succeeded")]):
                poll_payments(pool, checkout)
            with pool.connection() as db:
                ticket = db.execute("SELECT t.id FROM tickets t JOIN order_items i ON i.id = t.id WHERE i.order_id = %s", (order,)).fetchone()["id"]
                refund = db.execute("SELECT request_refund(%s, %s) AS id", (ticket, user)).fetchone()["id"]
            response = {"id": refund_external, "payment_id": payment_external, "status": "pending",
                        "amount": {"value": "50.00", "currency": "RUB"}}
            with patch.object(checkout, "request", side_effect=[dict(data, status="succeeded"), response]):
                process_refunds(pool, None, checkout)
            with pool.connection() as db:
                attempt = db.execute("SELECT status, send_count FROM refund_attempts WHERE refund_id = %s", (refund,)).fetchone()
                self.assertEqual(attempt, {"status": "sent", "send_count": 1})
                db.execute("UPDATE refund_attempts SET next_action_at = now() WHERE refund_id = %s", (refund,))
            with patch.object(checkout, "request", return_value=dict(response, status="succeeded")) as request:
                process_refunds(pool, None, checkout)
                request.assert_called_once_with(f"/refunds/{refund_external}")
            with pool.connection() as db:
                self.assertEqual(db.execute("SELECT status FROM refunds WHERE id = %s", (refund,)).fetchone()["status"], "done")
                self.assertEqual(db.execute("SELECT send_count FROM refund_attempts WHERE refund_id = %s", (refund,)).fetchone()["send_count"], 1)

            # Покупатель открыл ссылку вовремя, но ввёл данные только после истечения брони.
            with pool.connection() as db:
                late_order = db.execute("SELECT book_order(%s, ARRAY[%s]) AS id", (user, seat)).fetchone()["id"]
                late_payment = db.execute("SELECT request_checkout(%s, %s, %s) AS id",
                                          (late_order, user, checkout.return_url(late_order))).fetchone()["id"]
            late_data = dict(data, id=f"payment-{uuid.uuid4()}", metadata={"order_id": str(late_order), "attempt_id": str(late_payment)})
            with patch.object(checkout, "request", return_value=dict(late_data, status="pending")):
                poll_payments(pool, checkout)
            with pool.connection() as db:
                db.execute("UPDATE orders SET created_at = now() - interval '20 minutes', held_until = now() - interval '5 minutes' WHERE id = %s", (late_order,))
                db.execute("SELECT expire_orders()")
                db.execute("UPDATE payments SET next_check_at = now() WHERE id = %s", (late_payment,))
            with patch.object(checkout, "request", return_value=dict(late_data, status="waiting_for_capture")):
                poll_payments(pool, checkout)
            with pool.connection() as db:
                self.assertEqual(db.execute("SELECT status FROM payments WHERE id = %s", (late_payment,)).fetchone()["status"], "voiding")
                db.execute("UPDATE payments SET next_check_at = now() WHERE id = %s", (late_payment,))
            with patch.object(checkout, "request", side_effect=[dict(late_data, status="waiting_for_capture"),
                                                                dict(late_data, status="canceled")]) as request:
                poll_payments(pool, checkout)
                self.assertTrue(request.call_args.args[0].endswith("/cancel"))
            with pool.connection() as db:
                self.assertEqual(db.execute("SELECT status FROM payments WHERE id = %s", (late_payment,)).fetchone()["status"], "cancelled")
                self.assertEqual(db.execute("SELECT status FROM orders WHERE id = %s", (late_order,)).fetchone()["status"], "expired")
                self.assertFalse(db.execute("SELECT EXISTS (SELECT FROM tickets t JOIN order_items i ON i.id = t.id WHERE i.order_id = %s) AS issued", (late_order,)).fetchone()["issued"])

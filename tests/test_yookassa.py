"""Настоящие SQL и HTTP-запросы адаптера с подменой транспорта. Ключ магазина не нужен."""
import io
import json
import os
import unittest
from unittest.mock import Mock, patch

import test_payment_retries as retries
from app import money
from app.main import get_order
from app.yookassa import ProtocolError, TestCheckout as Checkout


class ConfigurationTest(unittest.TestCase):
    def test_test_store_only(self):
        with patch.dict(os.environ, {}, clear=True):
            self.assertIsNone(Checkout.configured())
            os.environ["YOOKASSA_TEST_SHOP_ID"] = "123"
            with self.assertRaises(RuntimeError):
                Checkout.configured()
            os.environ["YOOKASSA_TEST_SECRET_KEY"] = "live_invalid"
            with self.assertRaises(RuntimeError):
                Checkout.configured()
            os.environ["YOOKASSA_TEST_SECRET_KEY"] = "test_example"
            self.assertIsInstance(Checkout.configured(), Checkout)
        with self.assertRaises(ProtocolError):
            Checkout.confirmation_url({"confirmation": {"confirmation_url": "https://yookassa.ru.example.org/"}})


class CheckoutTest(retries.PaymentFixture):
    provider = "yookassa_test"
    link = "https://yoomoney.ru/checkout/payments/v2/contract?orderId=test"

    def setUp(self):
        super().setUp()
        self.checkout = Checkout("123", "test_example", "http://localhost:8000")
        self.checkout.opener = Mock()
        self.requests = []
        self.payment_data = {
            "id": "test-payment", "test": True, "status": "pending",
            "amount": {"currency": "RUB", "value": "100.00"},
            "metadata": {"order_id": str(self.order), "attempt_id": str(self.payment)},
            "confirmation": {"type": "redirect", "confirmation_url": self.link},
        }

    def responses(self, *answers):
        answers = iter(answers)

        def handle(req, timeout):
            self.assertTrue(req.full_url.startswith("https://api.yookassa.ru/v3/"))
            path = req.full_url.split("/v3")[1]
            self.assertTrue(req.get_header("Authorization").startswith("Basic "))
            self.requests.append((req.get_method(), path, req.get_header("Idempotence-key"),
                                  json.loads(req.data) if req.data else None))
            response = next(answers)
            if isinstance(response, Exception):
                raise response
            return io.BytesIO(json.dumps(response).encode())

        self.checkout.opener.open.side_effect = handle

    def work(self):
        self.db.execute("UPDATE payments SET next_check_at=now() WHERE id=%s AND status='pending'", (self.payment,))
        money.process_payments(self.pool, None, self.checkout)
        return get_order(self.db, self.buyer, self.order)

    def test_redirect_capture_lost_reply_and_pending_refund(self):
        succeeded = dict(self.payment_data, status="succeeded")
        self.responses(self.payment_data, dict(self.payment_data, status="waiting_for_capture"),
                       TimeoutError(), succeeded)
        order = self.work()
        self.assertEqual(order["status"], "held")
        self.assertEqual(order["payment"]["confirmation_url"], self.link)
        self.assertIsNone(order["positions"][0]["ticket_id"])
        self.assertEqual(self.operation("create")["status"], "succeeded")
        method, path, key, payload = self.requests[0]
        self.assertEqual((method, path, key), ("POST", "/payments", str(self.operation("create")["idempotency_key"])))
        self.assertFalse(payload["capture"])
        self.assertEqual(payload["confirmation"], {"type": "redirect", "return_url": self.return_url})
        self.assertEqual(self.work()["status"], "paying")
        self.assertEqual(self.requests[1][:3], ("GET", "/payments/test-payment", None))
        self.assertEqual(self.requests[2][:3], ("POST", "/payments/test-payment/capture",
                                               str(self.operation("capture")["idempotency_key"])))
        self.db.execute("UPDATE payment_operations SET next_action_at=now() WHERE payment_id=%s AND action='capture'",
                        (self.payment,))
        paid = self.work()
        self.assertEqual(self.requests[-1][:2], ("GET", "/payments/test-payment"))
        self.assertEqual(paid["status"], "paid")
        self.assertIsNone(paid["payment"]["confirmation_url"])
        ticket = paid["positions"][0]["ticket_id"]
        refund = self.db.execute("SELECT request_refund(%s,%s) AS id", (ticket, self.buyer)).fetchone()["id"]
        pending = {"id": "ref-test", "payment_id": "test-payment", "status": "pending",
                   "amount": {"currency": "RUB", "value": "50.00"}}
        self.responses(succeeded, pending, dict(pending, status="succeeded"))
        money.process_refunds(self.pool, None, self.checkout)
        self.assertEqual(self.requests[-1][:2], ("POST", "/refunds"))
        self.assertEqual(self.requests[-1][3], {"payment_id": "test-payment", "amount": pending["amount"]})
        self.db.execute("UPDATE refund_attempts SET next_action_at=now() WHERE refund_id=%s", (refund,))
        money.process_refunds(self.pool, None, self.checkout)
        self.assertEqual(self.requests[-1][:2], ("GET", "/refunds/ref-test"))
        self.assertEqual(get_order(self.db, self.buyer, self.order)["refunds"][0]["status"], "done")

    def test_late_card_confirmation(self):
        self.responses(self.payment_data, dict(self.payment_data, status="waiting_for_capture"),
                       dict(self.payment_data, status="canceled", cancellation_details={"reason": "canceled_by_merchant"}))
        self.work()
        self.db.execute("UPDATE orders SET status='expired' WHERE id=%s", (self.order,))
        order = self.work()
        self.assertEqual(self.requests[-1][:2], ("POST", "/payments/test-payment/cancel"))
        self.assertEqual(order["payment"]["status"], "canceled")
        self.assertIsNone(order["positions"][0]["ticket_id"])
        self.assertIsNone(self.operation("capture"))

    def test_wrong_payment_stops_before_capture(self):
        self.responses(self.payment_data, dict(self.payment_data, test=False, status="waiting_for_capture"))
        self.work()
        order = self.work()
        self.assertTrue(order["payment"]["needs_review"])
        self.assertIsNone(order["payment"]["confirmation_url"])
        self.assertIsNone(self.operation("capture"))

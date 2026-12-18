"""Сбои между сохранением команды, выполнением в эмуляторе и приёмом ответа."""
import os
import sqlite3
import tempfile
import unittest
import uuid
from contextlib import nullcontext
from unittest.mock import Mock, patch
from urllib.error import HTTPError

import psycopg
from psycopg.rows import dict_row

from app import money, payment_emulator

DSN = os.getenv("COURSEWORK_TEST_DSN")


@unittest.skipUnless(DSN, "Укажите COURSEWORK_TEST_DSN отдельной тестовой БД")
class PaymentFixture(unittest.TestCase):
    provider = "emulator"

    def setUp(self):
        # Одна незавершённая транзакция изолирует наши задания от работающего API.
        self.db = psycopg.connect(DSN, row_factory=dict_row)
        self.addCleanup(self.db.close)
        self.pool = Mock()
        self.pool.connection.side_effect = lambda: nullcontext(self.db)
        self.db.execute("UPDATE payment_operations SET next_action_at = 'infinity' WHERE status = 'pending'")
        buyer = self.db.execute(
            "INSERT INTO users (first_name, last_name, email) VALUES ('Иван', 'Петров', %s) RETURNING id",
            (f"{uuid.uuid4()}@example.test",),
        ).fetchone()["id"]
        seat = self.db.execute("""
            WITH v AS (
                INSERT INTO venues (name, city, latitude, longitude) VALUES ('Зал', 'Москва', 0, 0) RETURNING id
            ), e AS (
                INSERT INTO events (venue_id, name, sales_start, sales_end, starts_at, ends_at)
                SELECT id, 'Джаз', now() - interval '1 day', now() + interval '1 day',
                       now() + interval '8 days', now() + interval '9 days' FROM v RETURNING id
            ), z AS (
                INSERT INTO event_zones (event_id, name, price) SELECT id, 'Партер', 100 FROM e RETURNING id
            )
            INSERT INTO event_seats (event_zone_id, seat_no) SELECT id, 1 FROM z RETURNING id
        """).fetchone()["id"]
        self.db.execute("""
            UPDATE events SET status = 'published' WHERE id = (
                SELECT z.event_id FROM event_seats s JOIN event_zones z ON s.event_zone_id = z.id WHERE s.id = %s
            )
        """, (seat,))
        self.db.execute("SET LOCAL ROLE coursework_app")
        self.order = self.db.execute("SELECT book_order(%s, ARRAY[%s]) AS id", (buyer, seat)).fetchone()["id"]
        self.buyer = buyer
        self.return_url = f"http://localhost:8000/?order_id={self.order}" if self.provider == "yookassa_test" else None
        self.payment = self.db.execute("SELECT request_payment(%s, %s, %s, %s) AS id",
                                       (self.order, buyer, self.provider, self.return_url)).fetchone()["id"]

    def operation(self, action):
        return self.db.execute("SELECT * FROM payment_operations WHERE payment_id = %s AND action = %s",
                               (self.payment, action)).fetchone()


class PaymentRetryTest(PaymentFixture):
    def test_lost_capture_response(self):
        calls = []

        def send(url, action, payment, key):
            op = payment_emulator.Operation(action=action, payment_id=payment["provider_txn_id"], amount=payment["amount"])
            result = payment_emulator.operate(op, key)
            if action == "capture":
                calls.append(key)
                if len(calls) == 1:
                    raise TimeoutError("Ответ потерян после списания")
            return result

        with tempfile.TemporaryDirectory() as folder, patch.object(money, "send", send), \
                patch.dict(os.environ, COURSEWORK_EMULATOR_DB=folder + "/ops.sqlite"):
            money.process_payments(self.pool, "local")
            row = self.operation("capture")
            self.assertEqual((row["status"], row["send_count"]), ("pending", 1))
            self.assertGreater(row["next_action_at"], row["last_sent_at"])
            self.assertIn("TimeoutError", row["failure_reason"])
            self.assertIsNone(money.prepare_payment(self.db))
            self.db.execute("UPDATE payment_operations SET next_action_at = now() WHERE payment_id = %s AND action = 'capture'",
                            (self.payment,))
            money.process_payments(self.pool, "local")
            self.assertEqual(calls, [row["idempotency_key"]] * 2)
            self.assertNotEqual(row["idempotency_key"], self.operation("create")["idempotency_key"])
            ledger = sqlite3.connect(folder + "/ops.sqlite")
            try:
                self.assertEqual(ledger.execute("SELECT count(*) FROM operations WHERE action='capture'").fetchone()[0], 1)
            finally:
                ledger.close()
        self.assertEqual(self.operation("create")["send_count"], 1)
        result = self.operation("capture")
        self.assertEqual((result["status"], result["send_count"], result["failure_reason"]), ("succeeded", 2, None))
        self.assertEqual(self.db.execute("SELECT count(*) AS n FROM tickets JOIN order_items USING(id) WHERE order_id = %s",
                                         (self.order,)).fetchone()["n"], 1)

    def test_expired_capture_needs_review(self):
        self.db.execute("UPDATE payments SET status='pending', next_check_at=now(), provider_txn_id=gen_random_uuid()::text WHERE id=%s", (self.payment,))
        self.db.execute("SELECT record_authorization(%s, true)", (self.payment,))
        self.db.execute("""
            UPDATE payment_operations SET first_sent_at = now() - interval '24 hours',
                last_sent_at = now() - interval '1 minute', send_count = 2
            WHERE payment_id = %s AND action = 'capture'
        """, (self.payment,))
        with patch.object(money, "send") as send:
            money.process_payments(self.pool, "local")
            send.assert_not_called()
        row = self.operation("capture")
        self.assertEqual((row["status"], row["next_action_at"], row["send_count"]), ("review", None, 2))
        self.assertTrue(row["failure_reason"])
        self.assertEqual(self.db.execute("SELECT status FROM orders WHERE id = %s", (self.order,)).fetchone()["status"], "paying")

    def test_conflict_requires_review(self):
        with patch.object(money, "send", side_effect=HTTPError("local", 409, "conflict", {}, None)):
            money.process_payments(self.pool, "local")
        row = self.operation("create")
        self.assertEqual(row["status"], "review")
        self.assertIn("409", row["failure_reason"])
        self.assertIsNone(money.prepare_payment(self.db))

    def test_late_authorization_schedules_void(self):
        self.db.execute("UPDATE orders SET status = 'expired' WHERE id = %s", (self.order,))
        self.db.execute("UPDATE payments SET status='pending', next_check_at=now(), provider_txn_id=gen_random_uuid()::text WHERE id=%s", (self.payment,))
        self.db.execute("SELECT record_authorization(%s, true)", (self.payment,))
        op = money.prepare_payment(self.db)
        self.assertEqual(op["action"], "cancel")
        self.assertNotEqual(op["idempotency_key"], self.operation("create")["idempotency_key"])
        self.assertIsNone(money.prepare_payment(self.db))
        self.db.execute("SELECT record_capture(%s, false)", (self.payment,))
        self.assertEqual(self.operation("cancel")["status"], "succeeded")
        self.assertIsNone(self.operation("capture"))

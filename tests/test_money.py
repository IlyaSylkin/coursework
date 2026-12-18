"""Проверки списания и возвратов через учебный эмулятор."""
import time
import unittest
import uuid
from datetime import datetime, timedelta, timezone

import psycopg

import test_booking as booking


@unittest.skipUnless(booking.DSN, "Укажите COURSEWORK_TEST_DSN отдельной тестовой БД")
class MoneyTest(unittest.TestCase):
    def eventual_order(self, order_id, token, ready):
        for _ in range(120):
            status, state = booking.api(f"/api/orders/{order_id}", token=token)
            self.assertEqual(status, 200, state)
            if ready(state):
                return state
            time.sleep(0.25)
        self.fail(f"Обработка заказа не завершилась: {state}")

    def test_payment_partial_refund_and_cancellation_remainder(self):
        organizer, organizer_token = booking.register("finance-organizer")
        buyer, buyer_token = booking.register("finance-buyer")
        with psycopg.connect(booking.DSN) as conn:
            org = conn.execute("INSERT INTO organizers (name, inn) VALUES ('Тест', %s) RETURNING id",
                               (str(uuid.uuid4().int % 10 ** 12).zfill(12),)).fetchone()[0]
            conn.execute("INSERT INTO organizer_members VALUES (%s, %s)", (org, organizer))
            venue = conn.execute("INSERT INTO venues (name, city, latitude, longitude) VALUES ('Зал', 'Москва', 0, 0) RETURNING id").fetchone()[0]
        now = datetime.now(timezone.utc)
        dates = {key: (now + timedelta(hours=hours)).isoformat() for key, hours in (
            ("sales_start", -1), ("sales_end", 190), ("starts_at", 192), ("ends_at", 194),
        )}
        status, draft = booking.api("/api/organizer/events", {"organizer_id": org, "venue_id": venue,
                                                             "name": "Тест оплаты и возврата", **dates}, organizer_token)
        self.assertEqual(status, 201, draft)
        event_id = draft["id"]
        organizer_path = f"/api/organizer/events/{event_id}"
        csv_bytes, content_type = booking.form("zone,row,seat\nПартер,1,1\n")
        self.assertEqual(booking.api(organizer_path + "/seats/import", csv_bytes, organizer_token, content_type)[0], 200)
        self.assertEqual(booking.api(organizer_path + "/publish", b"", organizer_token)[0], 200)
        seat = booking.api(f"/api/events/{event_id}/seats")[1]["seats"][0]["event_seat_id"]
        status, order = booking.api("/api/orders", {"seat_ids": [seat]}, buyer_token)
        self.assertEqual(status, 201, order)
        order_id = order["id"]
        self.assertIsNone(order["positions"][0]["ticket_id"])
        pay_path = f"/api/orders/{order_id}/pay"
        status, started = booking.api(pay_path, b"", buyer_token)
        self.assertEqual(status, 202, started)
        self.assertEqual(booking.api(pay_path, b"", buyer_token)[1], started)

        paid = self.eventual_order(order_id, buyer_token, lambda state: state["status"] == "paid")
        ticket = paid["positions"][0]["ticket_id"]
        self.assertIsNotNone(paid["positions"][0]["access_code"])

        # Ошибка после записи обязательства должна откатить все изменения возврата.
        with self.assertRaises(psycopg.errors.CheckViolation), psycopg.connect(booking.DSN) as conn:
            conn.execute("SELECT request_refund(%s, %s)", (ticket, buyer))
            conn.execute("UPDATE order_items SET price = discount WHERE id = %s", (ticket,))
        unchanged = booking.api(f"/api/orders/{order_id}", token=buyer_token)[1]
        self.assertEqual(unchanged["refunds"], [])
        self.assertEqual(unchanged["positions"][0]["status"], "sold")
        self.assertEqual(unchanged["positions"][0]["ticket_status"], "active")

        refund_path = f"/api/tickets/{ticket}/refund"
        status, refund = booking.api(refund_path, b"", buyer_token)
        self.assertEqual((status, refund["amount"]), (202, 50), refund)
        self.assertEqual(booking.api(refund_path, b"", buyer_token)[1]["id"], refund["id"])
        returned = self.eventual_order(order_id, buyer_token, lambda state: state["refunds"][0]["status"] == "done")
        self.assertEqual(returned["positions"][0]["ticket_status"], "void")
        self.assertTrue(booking.api(f"/api/events/{event_id}/seats")[1]["seats"][0]["available"])

        status, canceled = booking.api(organizer_path + "/cancel", {"reason": "Тест отмены"}, organizer_token)
        self.assertEqual(status, 200, canceled)
        returned = self.eventual_order(order_id, buyer_token, lambda state: len(state["refunds"]) == 2 and all(r["status"] == "done" for r in state["refunds"]))
        self.assertEqual([r["amount"] for r in returned["refunds"]], [50, 50])
        with psycopg.connect(booking.DSN) as conn:
            self.assertEqual(conn.execute("SELECT count(*) FROM payments WHERE order_id = %s AND status = 'succeeded'", (order_id,)).fetchone()[0], 1)
            self.assertEqual(conn.execute("SELECT count(*) FROM refund_attempts a JOIN refunds r ON r.id = a.refund_id WHERE r.order_id = %s AND a.status = 'succeeded'", (order_id,)).fetchone()[0], 2)
        status, report = booking.api("/api/organizer/revenue", token=organizer_token)
        self.assertEqual(status, 200, report)
        self.assertEqual((report[0]["charged"], report[0]["refunded"], report[0]["net_revenue"]), (100, 100, 0))

        report_base = "/api/organizer/reports/"
        monthly = booking.api(report_base + "monthly_turnover", token=organizer_token)[1]
        self.assertEqual([(r["charged"], r["refunded"], r["net"]) for r in monthly], [(100, 100, 0)])
        stock = booking.api(report_base + f"inventory?event_id={event_id}", token=organizer_token)[1]
        self.assertEqual([(r["capacity"], r["sold"], r["available"]) for r in stock], [(1, 0, 1)])
        zones = booking.api(report_base + f"zone_performance?event_id={event_id}", token=organizer_token)[1]
        self.assertEqual([(r["paid_positions"], r["refunded"], r["revenue_rank"]) for r in zones], [(1, 100, 1)])
        self.assertEqual(booking.api(report_base + f"inventory?event_id={event_id}", token=buyer_token)[1], [])


    def test_event_cancelled_while_payment_is_in_progress(self):
        buyer, _ = booking.register("late-buyer")
        organizer, _ = booking.register("late-organizer")
        with psycopg.connect(booking.DSN) as conn:
            org = conn.execute("INSERT INTO organizers (name, inn) VALUES ('Тест', %s) RETURNING id",
                               (str(uuid.uuid4().int % 10 ** 12).zfill(12),)).fetchone()[0]
            conn.execute("INSERT INTO organizer_members VALUES (%s, %s)", (org, organizer))
            venue = conn.execute("INSERT INTO venues (name, city, latitude, longitude) VALUES ('Зал', 'Москва', 0, 0) RETURNING id").fetchone()[0]
            events, seats = [], []
            for name in ("Отменённое", "Действующее"):
                event = conn.execute(
                    """
                    INSERT INTO events (venue_id, name, status, sales_start, sales_end, starts_at, ends_at)
                    VALUES (%s, %s, 'draft', now() - interval '1 day', now() + interval '1 day',
                            now() + interval '5 days', now() + interval '5 days 2 hours') RETURNING id
                    """, (venue, name),
                ).fetchone()[0]
                events.append(event)
                conn.execute("INSERT INTO event_organizers VALUES (%s, %s)", (event, org))
                zone = conn.execute("INSERT INTO event_zones (event_id, name, price) VALUES (%s, 'Партер', 100) RETURNING id", (event,)).fetchone()[0]
                seats.append(conn.execute("INSERT INTO event_seats (event_zone_id, row_no, seat_no) VALUES (%s, 1, 1) RETURNING id", (zone,)).fetchone()[0])
                conn.execute("UPDATE events SET status = 'published' WHERE id = %s", (event,))
            order = conn.execute("SELECT book_order(%s, %s)", (buyer, seats)).fetchone()[0]
            payment = conn.execute("SELECT request_payment(%s, %s)", (order, buyer)).fetchone()[0]
            conn.execute("UPDATE payments SET status='pending', next_check_at=now(), provider_txn_id = %s WHERE id = %s", (f"manual-{uuid.uuid4()}", payment))
            conn.execute("SELECT record_authorization(%s, true)", (payment,))
            # Результат в этом тесте передаём вручную после отмены события.
            conn.execute("""
                UPDATE payment_operations SET next_action_at = 'infinity'
                WHERE payment_id = %s AND action = 'capture'
            """, (payment,))
        with psycopg.connect(booking.DSN) as conn:
            self.assertEqual(conn.execute("SELECT status FROM orders WHERE id = %s", (order,)).fetchone()[0], "paying")
            self.assertIsNotNone(conn.execute("SELECT idempotency_key FROM payment_operations WHERE payment_id = %s AND action = 'capture'", (payment,)).fetchone()[0])
            conn.execute("SELECT cancel_event(%s, %s, 'Тест отмены во время списания')", (events[0], organizer))
            conn.execute("SELECT process_cancellation(%s)", (events[0],))
            self.assertEqual(conn.execute("SELECT count(*) FROM refunds WHERE order_id = %s", (order,)).fetchone()[0], 0)
        with psycopg.connect(booking.DSN) as conn:
            conn.execute("SELECT record_capture(%s, true)", (payment,))
            conn.execute("SELECT record_capture(%s, true)", (payment,))
            verification = conn.execute(
                """
                SELECT loc.event_id, i.status, t.status, r.amount, r.reason
                FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
                LEFT JOIN tickets t ON t.id = i.id LEFT JOIN refunds r ON r.order_item_id = i.id
                WHERE i.order_id = %s ORDER BY loc.event_id
                """, (order,),
            ).fetchall()
            self.assertEqual(verification, [(events[0], "cancelled", None, 100, "event_cancelled"),
                                            (events[1], "sold", "active", None, None)])


if __name__ == "__main__":
    unittest.main()

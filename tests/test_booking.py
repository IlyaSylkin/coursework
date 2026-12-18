"""Проверка API и конкурентной брони на отдельной учебной БД."""
import concurrent.futures
import json
import os
import time
import unittest
import urllib.error
import urllib.request
import uuid
from datetime import datetime, timedelta, timezone

import psycopg


API = os.environ.get("COURSEWORK_TEST_API", "http://127.0.0.1:8000")
DSN = os.environ.get("COURSEWORK_TEST_DSN")


def api(path, body=None, token=None, content_type="application/json", *, method=None):
    data = json.dumps(body).encode() if isinstance(body, dict) else body
    headers = {"Content-Type": content_type}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    request = urllib.request.Request(API + path, data=data, headers=headers,
                                     method=method or ("POST" if data is not None else "GET"))
    try:
        response = urllib.request.urlopen(request, timeout=10)
    except urllib.error.HTTPError as error:
        response = error
    with response:
        return response.status, json.load(response)


def form(csv_text):
    boundary = uuid.uuid4().hex
    body = (f"--{boundary}\r\nContent-Disposition: form-data; name=\"price\"\r\n\r\n100.00\r\n"
            f"--{boundary}\r\nContent-Disposition: form-data; name=\"csv_file\"; filename=\"seats.csv\"\r\n"
            f"Content-Type: text/csv\r\n\r\n{csv_text}\r\n--{boundary}--\r\n")
    return body.encode(), f"multipart/form-data; boundary={boundary}"


def register(role):
    email = f"{role}-{uuid.uuid4().hex}@example.test"
    status, response = api("/api/auth/register", {"first_name": "Анна", "last_name": "Орлова",
                                                   "email": email, "password": "learner-fixture-2026"})
    if status != 201:
        raise AssertionError(response)
    with psycopg.connect(DSN) as conn:
        user_id = conn.execute("SELECT id FROM users WHERE email = %s", (email,)).fetchone()[0]
    return user_id, response["access_token"]


@unittest.skipUnless(DSN, "Укажите COURSEWORK_TEST_DSN отдельной тестовой БД")
class BookingTest(unittest.TestCase):
    def test_import_publish_and_concurrent_booking(self):
        organizer, organizer_token = register("organizer")
        buyer, buyer_token = register("buyer")
        competitor, competitor_token = register("competitor")
        with psycopg.connect(DSN) as conn:
            org = conn.execute("INSERT INTO organizers (name, inn) VALUES ('Тест', %s) RETURNING id",
                               (str(uuid.uuid4().int % 10 ** 12).zfill(12),)).fetchone()[0]
            conn.execute("INSERT INTO organizer_members VALUES (%s, %s)", (org, organizer))
            venue = conn.execute("INSERT INTO venues (name, city, latitude, longitude) VALUES ('Зал', 'Москва', 0, 0) RETURNING id").fetchone()[0]
        now = datetime.now(timezone.utc)
        dates = {key: (now + timedelta(hours=hours)).isoformat() for key, hours in (
            ("sales_start", -1), ("sales_end", 1), ("starts_at", 2), ("ends_at", 3),
        )}
        status, draft = api("/api/organizer/events", {"organizer_id": org, "venue_id": venue,
                                                     "name": "Тестовая публикация", **dates}, organizer_token)
        self.assertEqual(status, 201, draft)
        event_id = draft["id"]
        organizer_path = f"/api/organizer/events/{event_id}"
        self.assertEqual(api(f"/api/events/{event_id}/seats")[0], 404)
        csv_bytes, content_type = form("zone,row,seat\nПартер,1,1\nПартер,1,2\nПартер,1,2\nБалкон,0,1\nТанцпол,,1\n")
        status, imported = api(organizer_path + "/seats/import", csv_bytes, organizer_token, content_type)
        self.assertEqual(status, 200, imported)
        self.assertEqual((imported["added"], len(imported["rejected"])), (3, 2))
        status, repeated = api(organizer_path + "/seats/import", csv_bytes, organizer_token, content_type)
        self.assertEqual(status, 200, repeated)
        self.assertEqual((repeated["added"], repeated["already_present"]), (0, 3))
        status, details = api(organizer_path, token=organizer_token)
        self.assertEqual(status, 200, details)
        self.assertEqual(len(details["zones"]), 2)
        zone = next(z for z in details["zones"] if z["name"] == "Танцпол")
        price_path = f"{organizer_path}/zones/{zone['id']}/price"
        self.assertEqual(api(price_path, {"price": 0}, organizer_token, method="PUT")[0], 422)
        self.assertEqual(api(price_path, {"price": 150}, organizer_token, method="PUT")[0], 200)
        self.assertEqual(api(organizer_path, token=buyer_token)[0], 404)
        status, changed = api(organizer_path, {"venue_id": venue, "name": "Тестовая публикация после правки", **dates},
                              organizer_token, method="PUT")
        self.assertEqual(status, 200, changed)
        self.assertEqual(api(organizer_path, token=organizer_token)[1]["name"], "Тестовая публикация после правки")
        status, published = api(organizer_path + "/publish", b"", organizer_token)
        self.assertEqual(status, 200, published)
        self.assertEqual(api(price_path, {"price": 200}, organizer_token, method="PUT")[0], 409)
        # Символы LIKE в поиске трактуются как часть текста.
        self.assertNotIn(event_id, [e["id"] for e in api("/api/events?q=%25")[1]])
        self.assertEqual(api(organizer_path + "/seats/import", csv_bytes, organizer_token, content_type)[0], 409)
        self.assertEqual(api(organizer_path, token=organizer_token, method="DELETE")[0], 409)
        with self.assertRaises(psycopg.errors.CheckViolation), psycopg.connect(DSN) as conn:
            conn.execute("UPDATE event_zones SET price = 999 WHERE event_id = %s", (event_id,))
        status, layout = api(f"/api/events/{event_id}/seats")
        self.assertEqual(status, 200, layout)
        self.assertEqual(next(s["price"] for s in layout["seats"] if s["zone"] == "Танцпол"), 150)
        first, second = [seat["event_seat_id"] for seat in layout["seats"] if seat["zone"] == "Партер"]

        def competing_order():
            with psycopg.connect(DSN, application_name=f"coursework-competitor-{event_id}") as conn:
                conn.execute("SET statement_timeout = '8s'")
                conn.execute("SELECT set_config('app.actor_id', %s, true)", (str(competitor),))
                conn.execute("SELECT book_order(%s, %s)", (competitor, [first, second]))

        with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool, psycopg.connect(DSN) as conn:
            conn.execute("SELECT set_config('app.actor_id', %s, true)", (str(buyer),))
            booked = conn.execute("SELECT book_order(%s, %s)", (buyer, [second])).fetchone()[0]
            competitor_result = pool.submit(competing_order)
            with psycopg.connect(DSN, autocommit=True) as observer:
                for _ in range(80):
                    waiting = observer.execute(
                        "SELECT 1 FROM pg_stat_activity WHERE application_name = %s AND wait_event_type = 'Lock'",
                        (f"coursework-competitor-{event_id}",),
                    ).fetchone()
                    if waiting:
                        break
                    time.sleep(0.05)
            conn.commit()
            self.assertTrue(waiting, "Второе подключение должно ждать завершения первой брони")
            with self.assertRaises(psycopg.errors.UniqueViolation):
                competitor_result.result(timeout=9)

        self.assertEqual(api(f"/api/orders/{booked}", token=competitor_token)[0], 404)
        status, booking = api(f"/api/orders/{booked}", token=buyer_token)
        self.assertEqual((status, booking["status"], booking["amount"]), (200, "held", 100))
        status, conflict = api("/api/orders", {"seat_ids": [first, second]}, competitor_token)
        self.assertEqual(status, 409, conflict)
        status, invalid = api("/api/orders", {"seat_ids": [first, first]}, competitor_token)
        self.assertEqual(status, 422, invalid)
        with psycopg.connect(DSN) as conn:
            self.assertEqual(conn.execute("SELECT count(*) FROM orders WHERE user_id = %s", (competitor,)).fetchone()[0], 0)
            self.assertEqual(conn.execute("SELECT count(*) FROM order_items WHERE event_seat_id = %s", (first,)).fetchone()[0], 0)
            self.assertEqual(conn.execute("SELECT count(*) FROM audit_log WHERE entity = 'orders' AND actor_user_id = %s", (competitor,)).fetchone()[0], 0)
            self.assertEqual(conn.execute("SELECT count(*) FROM audit_log WHERE entity = 'events' AND entity_id = %s AND actor_user_id = %s", (event_id, organizer)).fetchone()[0], 3)

        status, spare = api("/api/orders", {"seat_ids": [first]}, competitor_token)
        self.assertEqual(status, 201, spare)
        # Блокировка при проверке FK не должна помешать снятию просроченной брони.
        with psycopg.connect(DSN) as reader, psycopg.connect(DSN) as conn:
            reader.execute("SELECT id FROM orders WHERE id = %s FOR KEY SHARE", (spare["id"],))
            conn.execute("SET LOCAL lock_timeout = '2s'")
            conn.execute("UPDATE orders SET created_at = now() - interval '20 minutes', held_until = now() - interval '5 minutes' WHERE id = %s", (spare["id"],))
            conn.execute("SELECT expire_orders()")
            expired = conn.execute("SELECT status FROM order_items WHERE order_id = %s", (spare["id"],)).fetchone()[0]
            self.assertEqual(expired, "expired")
        self.assertEqual(api("/api/orders", {"seat_ids": [first]}, buyer_token)[0], 201)

        status, disposable = api("/api/organizer/events", {"organizer_id": org, "venue_id": venue,
                                                          "name": "Черновик для удаления", **dates}, organizer_token)
        self.assertEqual(status, 201, disposable)
        discard = f"/api/organizer/events/{disposable['id']}"
        self.assertEqual(api(discard + "/seats/import", csv_bytes, organizer_token, content_type)[0], 200)
        self.assertEqual(api(discard, token=buyer_token, method="DELETE")[0], 404)
        self.assertEqual(api(discard, token=organizer_token, method="DELETE")[0], 200)
        self.assertEqual(api(discard, token=organizer_token)[0], 404)



if __name__ == "__main__":
    unittest.main()

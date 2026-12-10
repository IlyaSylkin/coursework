"""Двухстадийная оплата через API тестового магазина ЮKassa."""
import base64
import json
import logging
import os
import re
import urllib.error
import urllib.request
import uuid
from datetime import datetime, timedelta, timezone
from decimal import Decimal, InvalidOperation
from urllib.parse import urlsplit

from psycopg_pool import ConnectionPool


logger = logging.getLogger(__name__)


class ProtocolError(ValueError):
    """Ответ требует ручной сверки перед новой денежной операцией."""


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class TestCheckout:
    api_url = "https://api.yookassa.ru/v3"

    def __init__(self, shop_id: str, secret: str, return_origin: str):
        parsed = urlsplit(return_origin)
        local = parsed.scheme == "http" and parsed.hostname in {"localhost", "127.0.0.1"}
        if not (shop_id.isascii() and shop_id.isdecimal() and re.fullmatch(r"test_[A-Za-z0-9_-]+", secret)):
            raise RuntimeError("Нужны идентификатор и ключ test_ тестового магазина ЮKassa")
        if not parsed.hostname or parsed.username or parsed.password or parsed.path not in {"", "/"} \
           or parsed.query or parsed.fragment or not (parsed.scheme == "https" or local):
            raise RuntimeError("Укажите HTTPS-адрес приложения или локальный HTTP-адрес для возврата после оплаты")
        self.origin = return_origin.rstrip("/")
        self.authorization = "Basic " + base64.b64encode(f"{shop_id}:{secret}".encode()).decode()
        self.opener = urllib.request.build_opener(NoRedirect())

    @classmethod
    def configured(cls) -> "TestCheckout | None":
        mode = os.getenv("COURSEWORK_PAYMENT_MODE", "emulator")
        if mode == "emulator":
            return None
        if mode != "yookassa_test":
            raise RuntimeError("Допустимы только режимы emulator и yookassa_test")
        return cls(os.getenv("YOOKASSA_TEST_SHOP_ID", ""), os.getenv("YOOKASSA_TEST_SECRET_KEY", ""),
                   os.getenv("COURSEWORK_PUBLIC_ORIGIN", ""))

    def return_url(self, order_id: int) -> str:
        return f"{self.origin}/?order_id={order_id}"

    def request(self, path: str, *, payload: dict | None = None, key=None) -> dict:
        headers = {"Authorization": self.authorization, "Accept": "application/json"}
        data = None
        if payload is not None:
            data = json.dumps(payload).encode()
            headers.update({"Content-Type": "application/json", "Idempotence-Key": str(key)})
        req = urllib.request.Request(self.api_url + path, data=data, headers=headers)
        with self.opener.open(req, timeout=5) as response:
            return json.load(response)

    @staticmethod
    def object_id(value: str) -> str:
        if not isinstance(value, str) or not re.fullmatch(r"[A-Za-z0-9-]{1,100}", value):
            raise ProtocolError("Некорректный ID объекта ЮKassa")
        return value

    @staticmethod
    def amount(value: Decimal) -> dict:
        return {"value": f"{value:.2f}", "currency": "RUB"}

    @classmethod
    def verify(cls, response: dict, expected: Decimal, *, require_test: bool = True) -> str:
        if not isinstance(response, dict):
            raise ProtocolError("Некорректный ответ ЮKassa")
        amount = response.get("amount")
        try:
            matches = isinstance(amount, dict) and amount.get("currency") == "RUB" \
                and Decimal(amount.get("value", "NaN")) == expected
        except (InvalidOperation, TypeError):
            matches = False
        if (require_test and response.get("test") is not True) or not matches:
            raise ProtocolError("Метка тестового режима, валюта или сумма ЮKassa не совпали")
        return cls.object_id(response.get("id"))

    @classmethod
    def verify_payment(cls, response: dict, payment: dict) -> str:
        external = cls.verify(response, payment["amount"])
        metadata = response.get("metadata")
        if not isinstance(metadata, dict) or metadata.get("order_id") != str(payment["order_id"]) \
           or metadata.get("attempt_id") != str(payment["id"]) \
           or (payment["external_payment_id"] and payment["external_payment_id"] != external):
            raise ProtocolError("Платёж ЮKassa относится к другой попытке")
        if response.get("status") not in {"pending", "waiting_for_capture", "succeeded", "canceled"}:
            raise ProtocolError("Неизвестный статус платежа ЮKassa")
        return external

    @staticmethod
    def confirmation_url(response: dict) -> str | None:
        confirmation = response.get("confirmation") or {}
        url = confirmation.get("confirmation_url") if isinstance(confirmation, dict) else None
        if not url:
            return None
        parsed = urlsplit(url)
        host = parsed.hostname or ""
        if parsed.scheme != "https" or parsed.username or parsed.password \
           or not any(host == root or host.endswith("." + root) for root in ("yookassa.ru", "yoomoney.ru")):
            raise ProtocolError("Адрес страницы оплаты ЮKassa не прошёл проверку")
        return url

    def payment(self, payment: dict) -> dict:
        external = payment["external_payment_id"]
        if external is None:
            return self.request("/payments", key=payment["authorization_key"], payload={
                "amount": self.amount(payment["amount"]), "capture": False,
                "confirmation": {"type": "redirect", "return_url": payment["return_url"]},
                "payment_method_data": {"type": "bank_card"},
                "description": f"Учебный заказ №{payment['order_id']}",
                "metadata": {"order_id": str(payment["order_id"]), "attempt_id": str(payment["id"])},
            })
        path = f"/payments/{self.object_id(external)}"
        result = self.request(path)
        self.verify_payment(result, payment)
        if result["status"] == "waiting_for_capture":
            if payment["status"] == "accepted":
                if datetime.now(timezone.utc) - payment["capture_requested_at"] >= timedelta(hours=24):
                    raise ProtocolError("Истекло окно безопасного повтора списания")
                return self.request(path + "/capture", key=payment["capture_key"],
                                    payload={"amount": self.amount(payment["amount"])})
            if payment["status"] == "voiding":
                return self.request(path + "/cancel", key=uuid.uuid5(payment["authorization_key"], "cancel"), payload={})
        return result

    def refund(self, refund: dict) -> dict:
        payment_id = self.object_id(refund["external_payment_id"])
        known_id = refund["provider_refund_id"]
        if known_id is None:
            payment = self.request(f"/payments/{payment_id}")
            if self.verify(payment, refund["payment_amount"]) != payment_id or payment.get("status") != "succeeded":
                raise ProtocolError("Исходный тестовый платёж не подтверждён")
            response = self.request("/refunds", key=refund["idempotency_key"],
                                    payload={"payment_id": payment_id, "amount": self.amount(refund["amount"])})
        else:
            response = self.request(f"/refunds/{self.object_id(known_id)}")
        external = self.verify(response, refund["amount"], require_test=False)
        if response.get("payment_id") != payment_id or (known_id and known_id != external) \
           or response.get("status") not in {"pending", "succeeded", "canceled"}:
            raise ProtocolError("Ответ относится к другой операции возврата")
        return response


def poll_payments(pool: ConnectionPool, checkout: TestCheckout) -> None:
    # Сначала фиксируем окно повтора. HTTP-запрос выполняется после COMMIT.
    with pool.connection() as conn:
        conn.execute("""
            UPDATE payments p SET status = 'cancelled' FROM orders o
            WHERE o.id = p.order_id AND o.status IN ('expired', 'cancelled') AND p.provider = 'yookassa_test'
              AND p.status = 'created' AND p.authorization_first_sent_at IS NULL
        """)
        conn.execute("""
            UPDATE payments SET provider_review_reason = 'Истекло окно идемпотентности создания'
            WHERE provider = 'yookassa_test' AND status = 'created' AND external_payment_id IS NULL
              AND provider_review_reason IS NULL AND authorization_first_sent_at <= now() - interval '24 hours'
        """)
        payments = conn.execute("""
            WITH due AS (
                SELECT id FROM payments WHERE provider = 'yookassa_test' AND provider_review_reason IS NULL
                  AND status IN ('created', 'accepted', 'voiding') AND next_check_at <= now()
                ORDER BY next_check_at, id LIMIT 8 FOR UPDATE SKIP LOCKED
            )
            UPDATE payments p SET next_check_at = now() + interval '5 seconds',
                authorization_first_sent_at = coalesce(p.authorization_first_sent_at, now())
            FROM due WHERE p.id = due.id RETURNING p.*
        """).fetchall()
    for payment in payments:
        try:
            result = checkout.payment(payment)
            external = checkout.verify_payment(result, payment)
            confirmation = checkout.confirmation_url(result) if result["status"] == "pending" else None
            record_result(pool, payment, result["status"], external, confirmation)
        except ProtocolError as exc:
            with pool.connection() as conn:
                conn.execute("UPDATE payments SET provider_review_reason = %s WHERE id = %s", (str(exc), payment["id"]))
        except urllib.error.HTTPError as exc:
            if exc.code in {400, 401, 403, 404}:
                with pool.connection() as conn:
                    conn.execute("UPDATE payments SET provider_review_reason = %s WHERE id = %s",
                                 (f"ЮKassa вернула HTTP {exc.code}", payment["id"]))
            else:
                logger.warning("Тестовый платёж %s ожидает сверки (HTTP %s)", payment["id"], exc.code)
        except (OSError, ValueError):
            logger.warning("Тестовый платёж %s ожидает сверки", payment["id"])


def record_result(pool: ConnectionPool, payment: dict, status: str, external: str, confirmation: str | None) -> None:
    payment_id = payment["id"]
    if payment["status"] == "created":
        with pool.connection() as conn:
            conn.execute("""
                UPDATE payments SET external_payment_id = %s,
                    confirmation_url = coalesce(%s, confirmation_url)
                WHERE id = %s AND (external_payment_id IS NULL OR external_payment_id = %s)
            """, (external, confirmation, payment_id, external))
        if status == "succeeded":
            with pool.connection() as conn:
                review = conn.execute("""
                    UPDATE payments SET provider_review_reason = 'Получено списание до команды подтверждения'
                    WHERE id = %s AND status = 'created'
                """, (payment_id,))
                if not review.rowcount:
                    conn.execute("SELECT record_capture(%s, true)", (payment_id,))
        if status in {"waiting_for_capture", "canceled"}:
            with pool.connection() as conn:
                conn.execute("SELECT record_authorization(%s, %s)", (payment_id, status == "waiting_for_capture"))
    elif status in {"succeeded", "canceled"}:
        with pool.connection() as conn:
            conn.execute("SELECT record_capture(%s, %s)", (payment_id, status == "succeeded"))

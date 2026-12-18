"""Двухстадийная оплата через API тестового магазина ЮKassa."""
import base64
import json
import os
import re
import urllib.request
from decimal import Decimal, InvalidOperation
from urllib.parse import urlsplit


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
        mode = os.getenv("COURSEWORK_PAYMENT_MODE", "auto")
        if mode == "auto":
            mode = "yookassa_test" if os.getenv("YOOKASSA_TEST_SHOP_ID") or os.getenv("YOOKASSA_TEST_SECRET_KEY") else "emulator"
        if mode == "emulator":
            return None
        if mode != "yookassa_test":
            raise RuntimeError("Допустимы режимы auto, emulator и yookassa_test")
        return cls(os.getenv("YOOKASSA_TEST_SHOP_ID", ""), os.getenv("YOOKASSA_TEST_SECRET_KEY", ""),
                   os.getenv("COURSEWORK_PUBLIC_ORIGIN", "http://localhost:8000"))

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
        details = response.get("cancellation_details")
        if details is not None and (not isinstance(details, dict) or not isinstance(details.get("reason"), str)):
            raise ProtocolError("Некорректная причина отмены")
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
           or metadata.get("attempt_id") != str(payment["payment_id"]) \
           or (payment["provider_txn_id"] and payment["provider_txn_id"] != external):
            raise ProtocolError("Платёж ЮKassa относится к другой попытке")
        if response.get("status") not in ("pending", "waiting_for_capture", "succeeded", "canceled"):
            raise ProtocolError("Неизвестный статус платежа ЮKassa")
        return external

    @staticmethod
    def confirmation_url(response: dict) -> str | None:
        confirmation = response.get("confirmation") or {}
        url = confirmation.get("confirmation_url") if isinstance(confirmation, dict) else None
        if not url:
            return None
        if not isinstance(url, str) or "\\" in url or any(c.isspace() for c in url):
            raise ProtocolError("Некорректная ссылка подтверждения")
        parsed = urlsplit(url)
        host = parsed.hostname or ""
        if parsed.scheme != "https" or parsed.username or parsed.password \
           or not any(host == root or host.endswith("." + root) for root in ("yookassa.ru", "yoomoney.ru")):
            raise ProtocolError("Адрес страницы оплаты ЮKassa не прошёл проверку")
        return url

    def payment(self, payment: dict) -> dict:
        external = payment["provider_txn_id"]
        if payment["action"] == "create":
            return self.request("/payments", key=payment["idempotency_key"], payload={
                "amount": self.amount(payment["amount"]), "capture": False,
                "confirmation": {"type": "redirect", "return_url": payment["return_url"]},
                "payment_method_data": {"type": "bank_card"},
                "description": f"Учебный заказ №{payment['order_id']}",
                "metadata": {"order_id": str(payment["order_id"]), "attempt_id": str(payment["payment_id"])},
            })
        path = f"/payments/{self.object_id(external)}"
        # После потери ответа сначала проверяем состояние уже известного платежа.
        if payment["action"] == "check" or payment["send_count"] > 1:
            result = self.request(path)
            self.verify_payment(result, payment)
            if payment["action"] == "check" or result["status"] != "waiting_for_capture":
                return result
        if payment["action"] == "capture":
            return self.request(path + "/capture", key=payment["idempotency_key"],
                                payload={"amount": self.amount(payment["amount"])})
        if payment["action"] == "cancel":
            return self.request(path + "/cancel", key=payment["idempotency_key"], payload={})
        raise ProtocolError("Неизвестная команда платежа")

    def refund(self, refund: dict) -> dict:
        payment_id = self.object_id(refund["provider_txn_id"])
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
           or response.get("status") not in ("pending", "succeeded", "canceled"):
            raise ProtocolError("Ответ относится к другой операции возврата")
        return response

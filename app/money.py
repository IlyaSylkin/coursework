"""Отправка сохранённых заданий провайдеру и запись результата."""
import json
import logging
import urllib.error
import urllib.request

from psycopg import Connection
from psycopg_pool import ConnectionPool

from app.yookassa import ProtocolError, TestCheckout, poll_payments


logger = logging.getLogger(__name__)


def send(url: str, action: str, operation: dict, key) -> dict:
    data = json.dumps({"action": action, "payment_id": operation["provider_txn_id"],
                       "amount": str(operation["amount"])}).encode()
    request = urllib.request.Request(url + "/operations", data=data,
                                     headers={"Content-Type": "application/json", "Idempotence-Key": str(key)})
    with urllib.request.urlopen(request, timeout=3) as response:
        return json.load(response)


def process_payments(pool: ConnectionPool, url: str) -> None:
    with pool.connection() as conn:
        payments = conn.execute(
            """
            SELECT id, status, provider_txn_id, amount, authorization_key, capture_key FROM payments
            WHERE status IN ('created', 'accepted', 'voiding') AND authorization_key IS NOT NULL
              AND provider = 'emulator'
            ORDER BY id LIMIT 20
            """
        ).fetchall()
    for payment in payments:
        action = {"created": "authorize", "accepted": "capture", "voiding": "void"}[payment["status"]]
        key = payment["capture_key"] if action == "capture" else payment["authorization_key"]
        try:
            result = send(url, action, payment, key)
        except (OSError, ValueError):
            logger.warning("Операция %s ожидает сверки (%s)", payment["id"], action)
            continue
        with pool.connection() as conn:
            if action == "authorize":
                conn.execute("SELECT record_authorization(%s, %s)", (payment["id"], result["status"] == "authorized"))
            else:
                conn.execute("SELECT record_capture(%s, %s)", (payment["id"], result["status"] == "succeeded"))


def process_cancellations(pool: ConnectionPool) -> None:
    with pool.connection() as conn:
        jobs = conn.execute("SELECT event_id FROM event_cancellations WHERE processed_at IS NULL ORDER BY created_at LIMIT 20").fetchall()
    for job in jobs:
        with pool.connection() as conn:
            conn.execute("SELECT process_cancellation(%s)", (job["event_id"],))


def prepare_refund(conn: Connection, providers: list[str]) -> dict | None:
    refund = conn.execute(
        """
        SELECT r.id, r.amount, p.provider, p.amount AS payment_amount, p.provider_txn_id,
               p.external_payment_id FROM refunds r JOIN payments p ON p.id = r.payment_id
        WHERE r.status = 'pending' AND p.provider = ANY(%s)
          AND NOT EXISTS (SELECT 1 FROM refund_attempts a WHERE a.refund_id = r.id AND a.status IN ('review', 'succeeded'))
          AND NOT EXISTS (SELECT 1 FROM refund_attempts a WHERE a.refund_id = r.id AND a.status IN ('pending', 'sent') AND a.next_action_at > now())
          AND (NOT EXISTS (SELECT 1 FROM refund_attempts a WHERE a.refund_id = r.id AND a.status = 'canceled')
               OR EXISTS (SELECT 1 FROM refund_attempts a WHERE a.refund_id = r.id AND a.status IN ('pending', 'sent')))
        ORDER BY r.requested_at, r.id LIMIT 1 FOR UPDATE OF r SKIP LOCKED
        """, (providers,),
    ).fetchone()
    if refund is None:
        return None
    attempt = conn.execute("SELECT id FROM refund_attempts WHERE refund_id = %s AND status IN ('pending', 'sent')",
                           (refund["id"],)).fetchone()
    if attempt is None:
        attempt = conn.execute("INSERT INTO refund_attempts (refund_id) VALUES (%s) RETURNING id", (refund["id"],)).fetchone()
    stale = conn.execute(
        """
        UPDATE refund_attempts SET status = 'review', failure_reason = 'Окно повтора истекло'
        WHERE id = %s AND provider_refund_id IS NULL AND first_sent_at <= now() - interval '24 hours'
        """,
        (attempt["id"],),
    )
    if stale.rowcount:
        return None
    ready = conn.execute(
        """
        UPDATE refund_attempts SET first_sent_at = CASE WHEN provider_refund_id IS NULL THEN coalesce(first_sent_at, now()) ELSE first_sent_at END,
               last_sent_at = CASE WHEN provider_refund_id IS NULL THEN now() ELSE last_sent_at END,
               send_count = send_count + (provider_refund_id IS NULL)::integer, next_action_at = now() + interval '10 seconds'
        WHERE id = %s RETURNING id AS attempt_id, idempotency_key, provider_refund_id
        """,
        (attempt["id"],),
    ).fetchone()
    return {**refund, **ready}


def process_refunds(pool: ConnectionPool, url: str | None, checkout: TestCheckout | None) -> None:
    providers = [provider for provider, client in (("emulator", url), ("yookassa_test", checkout)) if client]
    for _ in range(20):
        with pool.connection() as conn:
            refund = prepare_refund(conn, providers)
        if refund is None:
            return
        try:
            if refund["provider"] == "yookassa_test":
                result = checkout.refund(refund)
            else:
                result = send(url, "refund", refund, refund["idempotency_key"])
        except ProtocolError as exc:
            with pool.connection() as conn:
                conn.execute("UPDATE refund_attempts SET status = 'review', failure_reason = %s WHERE id = %s",
                             (str(exc), refund["attempt_id"]))
            continue
        except urllib.error.HTTPError as exc:
            if exc.code in {400, 401, 403, 404}:
                with pool.connection() as conn:
                    conn.execute("UPDATE refund_attempts SET status = 'review', failure_reason = %s WHERE id = %s AND status IN ('pending', 'sent')",
                                 (f"Провайдер вернул HTTP {exc.code}", refund["attempt_id"]))
            else:
                logger.warning("Возврат %s ожидает сверки (HTTP %s)", refund["id"], exc.code)
            continue
        except (OSError, ValueError):
            logger.warning("Возврат %s ожидает сверки", refund["id"])
            continue
        with pool.connection() as conn:
            conn.execute("SELECT 1 FROM refunds WHERE id = %s FOR UPDATE", (refund["id"],))
            status = "sent" if result["status"] == "pending" else result["status"]
            cancellation = result.get("cancellation_details") or {}
            reason = cancellation.get("reason", "Провайдер отклонил возврат") if status == "canceled" else None
            conn.execute(
                """
                UPDATE refund_attempts SET status = %s, provider_refund_id = %s, failure_reason = %s
                WHERE id = %s AND status IN ('pending', 'sent', 'review')
                """,
                (status, result["id"], reason, refund["attempt_id"]),
            )
            if result["status"] == "succeeded":
                conn.execute("UPDATE refunds SET status = 'done', completed_at = now() WHERE id = %s AND status = 'pending'", (refund["id"],))


def process_jobs(pool: ConnectionPool, url: str | None, checkout: TestCheckout | None = None) -> None:
    with pool.connection() as conn:
        conn.execute("SELECT expire_orders()")
    process_cancellations(pool)
    if url:
        process_payments(pool, url)
    if checkout:
        poll_payments(pool, checkout)
    if url or checkout:
        process_refunds(pool, url, checkout)

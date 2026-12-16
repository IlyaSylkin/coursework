"""Отправка сохранённых заданий провайдеру и запись результата."""
import http.client
import json
import logging
import urllib.error
import urllib.request

from psycopg import Connection
from psycopg_pool import ConnectionPool


logger = logging.getLogger(__name__)


def send(url: str, action: str, operation: dict, key) -> dict:
    data = json.dumps({"action": action, "payment_id": operation["provider_txn_id"],
                       "amount": str(operation["amount"])}).encode()
    request = urllib.request.Request(url + "/operations", data=data,
                                     headers={"Content-Type": "application/json", "Idempotence-Key": str(key)})
    with urllib.request.urlopen(request, timeout=3) as response:
        return json.load(response)


def prepare_payment(conn: Connection) -> dict | None:
    """Резервируем одну отправку до HTTP. После сбоя задание снова станет доступно."""
    operation = conn.execute(
        """
        SELECT op.payment_id, op.action, op.send_count, p.provider_txn_id, p.amount,
               op.idempotency_key, op.first_sent_at + interval '24 hours' <= now() AS expired
        FROM payment_operations op
        JOIN payments p ON p.id = op.payment_id
        WHERE op.status = 'pending' AND op.next_action_at <= now()
          AND p.status = CASE op.action WHEN 'authorize' THEN 'created'
                          WHEN 'capture' THEN 'accepted' ELSE 'voiding' END
        ORDER BY op.next_action_at, op.payment_id
        LIMIT 1 FOR UPDATE OF op SKIP LOCKED
        """
    ).fetchone()
    if operation is None:
        return None

    if operation["expired"]:
        payment_error(conn, operation, "Окно повтора истекло", review=True)
        return {**operation, "needs_review": True}

    # Увеличиваем интервал между повторами с 5 секунд до минуты.
    delay = min(60, 5 * 2 ** min(operation["send_count"], 4))
    conn.execute(
        """
        UPDATE payment_operations
        SET first_sent_at = coalesce(first_sent_at, now()), last_sent_at = now(),
            send_count = send_count + 1,
            next_action_at = least(now() + make_interval(secs => %s),
                                   coalesce(first_sent_at, now()) + interval '24 hours')
        WHERE payment_id = %s AND action = %s
        """,
        (delay, operation["payment_id"], operation["action"]),
    )
    operation["send_count"] += 1
    return operation


def payment_error(conn: Connection, operation: dict, reason: str, *, review: bool) -> None:
    # Запоздавшая ошибка не должна затереть уже полученный результат или новую отправку.
    conn.execute(
        """
        UPDATE payment_operations
        SET failure_reason = %s,
            status = CASE WHEN %s THEN 'review' ELSE 'pending' END,
            next_action_at = CASE WHEN %s THEN NULL ELSE next_action_at END
        WHERE payment_id = %s AND action = %s AND status = 'pending' AND send_count = %s
        """,
        (reason, review, review, operation["payment_id"], operation["action"], operation["send_count"]),
    )


def process_payments(pool: ConnectionPool, url: str) -> None:
    for _ in range(20):
        with pool.connection() as conn:
            operation = prepare_payment(conn)
        if operation is None:
            return
        if operation.get("needs_review"):
            continue

        action = operation["action"]
        try:
            result = send(url, action, operation, operation["idempotency_key"])
        except urllib.error.HTTPError as exc:
            permanent = 400 <= exc.code < 500 and exc.code not in {408, 429}
            with pool.connection() as conn:
                payment_error(conn, operation, f"Провайдер вернул HTTP {exc.code}", review=permanent)
            continue
        except (OSError, ValueError, http.client.HTTPException) as exc:
            with pool.connection() as conn:
                payment_error(conn, operation, f"Нет ответа от провайдера ({type(exc).__name__})", review=False)
            continue

        with pool.connection() as conn:
            expected = ("authorized", "declined", "canceled") if action == "authorize" else ("succeeded", "canceled")
            if not isinstance(result, dict) or result.get("id") != operation["provider_txn_id"]:
                payment_error(conn, operation, "Не совпал идентификатор платежа", review=True)
            elif result.get("status") == "pending":
                continue
            elif result.get("status") not in expected:
                payment_error(conn, operation, "Неизвестный ответ провайдера", review=True)
            elif action == "authorize":
                conn.execute("SELECT record_authorization(%s, %s)",
                             (operation["payment_id"], result["status"] == "authorized"))
            else:
                conn.execute("SELECT record_capture(%s, %s)",
                             (operation["payment_id"], result["status"] == "succeeded"))


def process_cancellations(pool: ConnectionPool) -> None:
    with pool.connection() as conn:
        jobs = conn.execute("SELECT event_id FROM event_cancellations WHERE processed_at IS NULL ORDER BY created_at LIMIT 20").fetchall()
    for job in jobs:
        with pool.connection() as conn:
            conn.execute("SELECT process_cancellation(%s)", (job["event_id"],))


def prepare_refund(conn: Connection) -> dict | None:
    refund = conn.execute(
        """
        SELECT r.id, r.amount, p.amount AS payment_amount, p.provider_txn_id
        FROM refunds r JOIN payments p ON p.id = r.payment_id
        WHERE r.status = 'pending' AND p.provider_txn_id LIKE %s
          AND NOT EXISTS (SELECT 1 FROM refund_attempts a WHERE a.refund_id = r.id AND a.status IN ('review', 'succeeded'))
          AND NOT EXISTS (SELECT 1 FROM refund_attempts a WHERE a.refund_id = r.id AND a.status IN ('pending', 'sent') AND a.next_action_at > now())
          AND (NOT EXISTS (SELECT 1 FROM refund_attempts a WHERE a.refund_id = r.id AND a.status = 'canceled')
               OR EXISTS (SELECT 1 FROM refund_attempts a WHERE a.refund_id = r.id AND a.status IN ('pending', 'sent')))
        ORDER BY r.requested_at, r.id LIMIT 1 FOR UPDATE OF r SKIP LOCKED
        """,
        ("emulator-%",),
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


def process_refunds(pool: ConnectionPool, url: str) -> None:
    for _ in range(20):
        with pool.connection() as conn:
            refund = prepare_refund(conn)
        if refund is None:
            return
        try:
            result = send(url, "refund", refund, refund["idempotency_key"])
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


def process_jobs(pool: ConnectionPool, url: str | None) -> None:
    with pool.connection() as conn:
        conn.execute("SELECT expire_orders()")
    process_cancellations(pool)
    if url:
        process_payments(pool, url)
        process_refunds(pool, url)

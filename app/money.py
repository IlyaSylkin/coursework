"""Отправка сохранённых заданий провайдеру и запись результата."""
import http.client
import json
import logging
import urllib.error
import urllib.request

from psycopg import Connection
from psycopg_pool import ConnectionPool

from app.yookassa import ProtocolError, TestCheckout


logger = logging.getLogger(__name__)


def send(url: str, action: str, operation: dict, key) -> dict:
    data = json.dumps({"action": action, "payment_id": operation["provider_txn_id"],
                       "amount": str(operation["amount"])}).encode()
    request = urllib.request.Request(url + "/operations", data=data,
                                     headers={"Content-Type": "application/json", "Idempotence-Key": str(key)})
    with urllib.request.urlopen(request, timeout=3) as response:
        return json.load(response)


def prepare_payment(conn: Connection, providers=("emulator",)) -> dict | None:
    """Резервируем одну отправку до HTTP. После сбоя задание снова станет доступно."""
    operation = conn.execute(
        """
        SELECT op.payment_id, op.action, op.send_count, p.provider_txn_id, p.amount,
               p.provider, p.order_id, p.return_url,
               op.idempotency_key, op.first_sent_at + interval '24 hours' <= now() AS expired
        FROM payment_operations op
        JOIN payments p ON p.id = op.payment_id
        WHERE op.status = 'pending' AND op.next_action_at <= now()
          AND p.provider = ANY(%s)
          AND p.status = CASE WHEN op.action = 'create' THEN 'created' ELSE 'waiting_for_capture' END
        ORDER BY op.next_action_at, op.payment_id
        LIMIT 1 FOR UPDATE OF op SKIP LOCKED
        """,
        (list(providers),),
    ).fetchone()
    if operation is None:
        return None

    if operation["provider"] == "emulator" and not operation["provider_txn_id"]:
        operation["provider_txn_id"] = "emulator-" + str(operation["idempotency_key"])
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


def prepare_check(conn: Connection) -> dict | None:
    """GET не создаёт команду и не расходует окно повторов POST."""
    return conn.execute("""
        WITH due AS (
            SELECT id FROM payments
            WHERE provider = 'yookassa_test' AND status = 'pending' AND next_check_at <= now()
            ORDER BY next_check_at, id LIMIT 1 FOR UPDATE SKIP LOCKED
        )
        UPDATE payments p SET next_check_at = clock_timestamp() + interval '5 seconds'
        FROM due WHERE p.id = due.id
        RETURNING p.id AS payment_id, p.order_id, p.provider, p.provider_txn_id, p.amount, 'check' AS action
    """).fetchone()


def save_payment(conn: Connection, op: dict, result: dict, link: str | None) -> None:
    pid, action, status = op["payment_id"], op["action"], result["status"]
    reason = (result.get("cancellation_details") or {}).get("reason")
    if action in ("capture", "cancel"):
        # При отмене события и при выдаче порядок один и тот же. Сначала события, затем заказ и платёж.
        if status in ("succeeded", "canceled"):
            conn.execute("SELECT record_capture(%s, %s)", (pid, status == "succeeded"))
            if status == "canceled" and reason:
                conn.execute("""UPDATE payments SET cancellation_reason = %s
                                WHERE id = %s AND status = 'canceled' AND cancellation_reason IS NULL""",
                             (reason, pid))
        return

    # Для создания и опроса берём заказ раньше платежа, как в record_authorization.
    conn.execute("SELECT id FROM orders WHERE id = %s FOR UPDATE", (op["order_id"],))
    if action == "create":
        created = conn.execute("""
            UPDATE payments SET status = 'pending', provider_txn_id = %s, confirmation_url = %s,
                   next_check_at = clock_timestamp() + interval '5 seconds'
            WHERE id = %s AND status = 'created'
        """, (result["id"], link, pid))
        if not created.rowcount:
            return
    updated = conn.execute("""
        UPDATE payments SET expires_at = coalesce(%s, expires_at),
               confirmation_url = coalesce(%s, confirmation_url), cancellation_reason = %s
        WHERE id = %s AND status = 'pending' AND provider_txn_id = %s AND review_reason IS NULL
    """, (result.get("expires_at"), link, reason, pid, result["id"]))
    if updated.rowcount and status in ("waiting_for_capture", "canceled"):
        conn.execute("SELECT record_authorization(%s, %s)", (pid, status == "waiting_for_capture"))


def run_payment(pool: ConnectionPool, url: str | None, checkout: TestCheckout | None, op: dict) -> None:
    action = op["action"]
    link = None
    try:
        if op["provider"] == "yookassa_test":
            result = checkout.payment(op)
            checkout.verify_payment(result, op)
            if result["status"] == "pending" and action in ("create", "check"):
                link = checkout.confirmation_url(result)
                if action == "create" and not link:
                    raise ProtocolError("Провайдер не прислал ссылку на оплату")
            if result["status"] == "succeeded" and action in ("create", "check"):
                raise ProtocolError("Неожиданное списание без команды capture")
        else:
            # Совместимость с журналом эмулятора до миграции 010.
            command = {"create": "authorize", "cancel": "void"}.get(action, action)
            result = send(url, command, op, op["idempotency_key"])
            if not isinstance(result, dict) or result.get("id") != op["provider_txn_id"]:
                raise ProtocolError("Не совпал идентификатор платежа")
            if action == "create":
                state = {"authorized": "waiting_for_capture", "declined": "canceled"}.get(result.get("status"))
                if not state:
                    raise ProtocolError("Неизвестный результат авторизации")
                result["status"] = state
            elif result.get("status") not in ("succeeded", "canceled"):
                raise ProtocolError("Неизвестный результат списания")
    except ProtocolError as exc:
        reason, review = str(exc), True
    except urllib.error.HTTPError as exc:
        reason = f"Провайдер вернул HTTP {exc.code}"
        review = 400 <= exc.code < 500 and exc.code not in {408, 429}
    except (OSError, ValueError, http.client.HTTPException) as exc:
        reason, review = f"Нет ответа от провайдера ({type(exc).__name__})", False
    else:
        with pool.connection() as conn:
            save_payment(conn, op, result, link)
        return
    with pool.connection() as conn:
        if action != "check":
            payment_error(conn, op, reason, review=review)
        elif review:
            conn.execute("""UPDATE payments SET review_reason = %s, next_check_at = NULL
                            WHERE id = %s AND status = 'pending'""", (reason, op["payment_id"]))


def enabled_providers(url: str | None, checkout: TestCheckout | None) -> list[str]:
    return [name for name, enabled in (("emulator", url), ("yookassa_test", checkout)) if enabled]


def process_payments(pool: ConnectionPool, url: str | None, checkout: TestCheckout | None = None) -> None:
    providers = enabled_providers(url, checkout)
    for check in ([True, False] if checkout else [False]):
        for _ in range(20):
            with pool.connection() as conn:
                op = prepare_check(conn) if check else prepare_payment(conn, providers)
            if op is None:
                break
            if not op.get("needs_review"):
                run_payment(pool, url, checkout, op)


def process_cancellations(pool: ConnectionPool) -> None:
    with pool.connection() as conn:
        jobs = conn.execute("SELECT event_id FROM event_cancellations WHERE processed_at IS NULL ORDER BY created_at LIMIT 20").fetchall()
    for job in jobs:
        with pool.connection() as conn:
            conn.execute("SELECT process_cancellation(%s)", (job["event_id"],))


def prepare_refund(conn: Connection, providers=("emulator",)) -> dict | None:
    refund = conn.execute(
        """
        SELECT r.id, r.amount, p.amount AS payment_amount, p.provider, p.provider_txn_id
        FROM refunds r JOIN payments p ON p.id = r.payment_id
        WHERE r.status = 'pending' AND p.provider = ANY(%s)
          AND NOT EXISTS (SELECT 1 FROM refund_attempts a WHERE a.refund_id = r.id AND a.status IN ('review', 'succeeded'))
          AND NOT EXISTS (SELECT 1 FROM refund_attempts a WHERE a.refund_id = r.id AND a.status IN ('pending', 'sent') AND a.next_action_at > now())
          AND (NOT EXISTS (SELECT 1 FROM refund_attempts a WHERE a.refund_id = r.id AND a.status = 'canceled')
               OR EXISTS (SELECT 1 FROM refund_attempts a WHERE a.refund_id = r.id AND a.status IN ('pending', 'sent')))
        ORDER BY r.requested_at, r.id LIMIT 1 FOR UPDATE OF r SKIP LOCKED
        """,
        (list(providers),),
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


def process_refunds(pool: ConnectionPool, url: str | None, checkout: TestCheckout | None = None) -> None:
    for _ in range(20):
        with pool.connection() as conn:
            refund = prepare_refund(conn, enabled_providers(url, checkout))
        if refund is None:
            return
        try:
            if refund["provider"] == "yookassa_test":
                result = checkout.refund(refund)
            else:
                result = send(url, "refund", refund, refund["idempotency_key"])
        except ProtocolError as exc:
            with pool.connection() as conn:
                conn.execute("""UPDATE refund_attempts SET status = 'review', failure_reason = %s
                                WHERE id = %s AND status IN ('pending', 'sent')""",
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
        except (OSError, ValueError, http.client.HTTPException):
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
    if url or checkout:
        process_payments(pool, url, checkout)
        process_refunds(pool, url, checkout)

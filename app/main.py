import asyncio
import logging
import os
from contextlib import asynccontextmanager, contextmanager, suppress
from decimal import Decimal
from pathlib import Path
from typing import Annotated

import jwt
import psycopg
from fastapi import Depends, FastAPI, File, Form, HTTPException, Query, Request, UploadFile
from fastapi.responses import FileResponse, JSONResponse
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from fastapi.staticfiles import StaticFiles
from psycopg.rows import dict_row
from psycopg_pool import ConnectionPool
from pydantic import AwareDatetime, BaseModel, Field, StringConstraints

from app import auth, money, reports, seating
from app.yookassa import TestCheckout


logger = logging.getLogger(__name__)
static_dir = Path(__file__).with_name("static")
bearer = HTTPBearer(auto_error=False)
Name = Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=100)]
Email = Annotated[str, StringConstraints(strip_whitespace=True, to_lower=True, max_length=100,
                                         pattern=r"^[^\s@]+@[^\s@]+\.[^\s@]+$")]
Password = Annotated[str, StringConstraints(min_length=10, max_length=128)]
Price = Annotated[Decimal, Field(ge=1, max_digits=10, decimal_places=2)]


class Credentials(BaseModel):
    email: Email
    password: Password


class Registration(Credentials):
    first_name: Name
    last_name: Name


class DraftFields(BaseModel):
    venue_id: int = Field(gt=0)
    name: Name
    description: str | None = Field(default=None, max_length=4000)
    sales_start: AwareDatetime
    sales_end: AwareDatetime
    starts_at: AwareDatetime
    ends_at: AwareDatetime


class Draft(DraftFields):
    organizer_id: int = Field(gt=0)


def check_event_dates(draft: DraftFields) -> None:
    if not draft.sales_start < draft.sales_end <= draft.starts_at < draft.ends_at:
        raise HTTPException(422, "Проверьте порядок дат продажи и мероприятия")


class Booking(BaseModel):
    seat_ids: list[Annotated[int, Field(gt=0)]] = Field(min_length=1, max_length=20)
    promo_code: str | None = Field(default=None, max_length=20)


class ZonePrice(BaseModel):
    price: Price


class Cancellation(BaseModel):
    reason: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=500)]


async def background_jobs(pool: ConnectionPool, payment_url: str | None, checkout: TestCheckout | None) -> None:
    while True:
        try:
            await asyncio.to_thread(money.process_jobs, pool, payment_url, checkout)
        except psycopg.Error:
            logger.exception("Сбой фоновой обработки")
        await asyncio.sleep(2)


@asynccontextmanager
async def lifespan(application: FastAPI):
    secret = os.environ["COURSEWORK_TOKEN_SECRET"]
    if len(secret.encode()) < 32:
        raise RuntimeError("COURSEWORK_TOKEN_SECRET должен содержать минимум 32 байта")
    application.state.checkout = TestCheckout.configured()
    pool = ConnectionPool(os.environ["COURSEWORK_DATABASE_URL"], kwargs={"row_factory": dict_row},
                          min_size=1, max_size=8, open=False)
    pool.open(wait=True)
    application.state.pool = pool
    application.state.secret = secret
    application.state.payment_url = os.environ.get("COURSEWORK_EMULATOR_URL")
    task = asyncio.create_task(background_jobs(pool, application.state.payment_url, application.state.checkout))
    try:
        yield
    finally:
        task.cancel()
        with suppress(asyncio.CancelledError):
            await task
        pool.close()


app = FastAPI(title="Сервис продажи билетов", lifespan=lifespan)
app.mount("/static", StaticFiles(directory=static_dir), name="static")


@contextmanager
def database(request: Request, actor: int | None = None):
    with request.app.state.pool.connection() as conn:
        if actor is not None:
            conn.execute("SELECT set_config('app.actor_id', %s, true)", (str(actor),))
        yield conn


def current_user(request: Request, header: Annotated[HTTPAuthorizationCredentials | None, Depends(bearer)]) -> int:
    if header:
        try:
            return auth.token_user(header.credentials, request.app.state.secret)
        except (jwt.InvalidTokenError, ValueError):
            pass
    raise HTTPException(401, "Требуется действующий токен", headers={"WWW-Authenticate": "Bearer"})


User = Annotated[int, Depends(current_user)]


@app.exception_handler(psycopg.Error)
async def database_error(request: Request, error: psycopg.Error):
    if error.diag.constraint_name == "uq_occupied_event_seat":
        return JSONResponse({"detail": "Одно из выбранных мест уже занято"}, status_code=409)
    if error.sqlstate in {"23505", "23514", "23503", "P0002", "40P01", "40001"}:
        statuses = {"P0002": 404, "23514": 422}
        public_errors = {"P0002", "23514"} if error.diag.constraint_name is None else set()
        detail = error.diag.message_primary if error.sqlstate in public_errors else "Конфликт данных. Обновите страницу и повторите запрос"
        return JSONResponse({"detail": detail}, status_code=statuses.get(error.sqlstate, 409))
    logger.error("Ошибка PostgreSQL в %s (%s)", request.url.path, error.sqlstate)
    return JSONResponse({"detail": "Ошибка базы данных"}, status_code=500)


@app.get("/", include_in_schema=False)
def index():
    return FileResponse(static_dir / "index.html")


@app.get("/health")
def health(request: Request):
    with database(request) as conn:
        conn.execute("SELECT 1")
    return {"status": "ok"}


@app.post("/api/auth/register", status_code=201)
def register(request: Request, registration: Registration):
    hashed = auth.password_hash(registration.password)
    with database(request) as conn:
        user = conn.execute(
            """
            INSERT INTO users (email, first_name, last_name, password_hash) VALUES (%s, %s, %s, %s)
            ON CONFLICT (email) DO NOTHING
            RETURNING id
            """,
            (registration.email, registration.first_name, registration.last_name, hashed),
        ).fetchone()
        if user is None:
            raise HTTPException(409, "Этот адрес уже занят")
    return {"access_token": auth.issue_token(user["id"], request.app.state.secret), "token_type": "bearer"}


@app.post("/api/auth/login")
def login(request: Request, credentials: Credentials):
    with database(request) as conn:
        user = conn.execute("SELECT id, password_hash FROM users WHERE lower(email) = %s", (credentials.email,)).fetchone()
    if not user or not user["password_hash"] or not auth.password_matches(credentials.password, user["password_hash"]):
        raise HTTPException(401, "Не удалось войти с этими данными")
    return {"access_token": auth.issue_token(user["id"], request.app.state.secret), "token_type": "bearer"}


@app.get("/api/events")
def events(request: Request, q: Annotated[str, Query(max_length=100)] = "",
           limit: Annotated[int, Query(ge=1, le=100)] = 30,
           offset: Annotated[int, Query(ge=0)] = 0,
           sort: Annotated[str, Query(pattern="^(soon|late)$")] = "soon"):
    escaped = q.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
    pattern = f"%{escaped}%"
    with database(request) as conn:
        return conn.execute(
            """
            SELECT e.id, e.name, e.description, e.starts_at, e.sales_start, e.sales_end,
                   v.name AS venue, v.city,
                   now() >= e.sales_start AND now() < e.sales_end AS sales_open
            FROM events e JOIN venues v ON v.id = e.venue_id
            WHERE e.status = 'published' AND e.starts_at > now()
              AND (e.name ILIKE %s ESCAPE '\\' OR v.name ILIKE %s ESCAPE '\\')
            ORDER BY CASE WHEN %s = 'soon' THEN e.starts_at END ASC,
                     CASE WHEN %s = 'late' THEN e.starts_at END DESC, e.id
            LIMIT %s OFFSET %s
            """,
            (pattern, pattern, sort, sort, limit, offset),
        ).fetchall()


@app.get("/api/events/{event_id}/seats")
def event_seats(request: Request, event_id: int):
    with database(request) as conn:
        event = conn.execute(
            """
            SELECT id, name, now() >= sales_start AND now() < sales_end AS sales_open
            FROM events WHERE id = %s AND status = 'published'
            """,
            (event_id,),
        ).fetchone()
        if event is None:
            raise HTTPException(404, "Мероприятие не найдено")
        seats = conn.execute(
            """
            SELECT zone, price, event_seat_id, row_no, seat_no, available FROM v_event_seating
            WHERE event_id = %s ORDER BY zone, row_no, seat_no
            """,
            (event_id,),
        ).fetchall()
    return {**event, "seats": seats}


@app.get("/api/organizer/options")
def organizer_options(request: Request, user_id: User):
    with database(request) as conn:
        organizers = conn.execute(
            "SELECT o.id, o.name FROM organizers o JOIN organizer_members m ON m.organizer_id = o.id WHERE m.user_id = %s ORDER BY o.name",
            (user_id,),
        ).fetchall()
        venues = conn.execute("SELECT id, name, city FROM venues ORDER BY name").fetchall() if organizers else []
    return {"organizers": organizers, "venues": venues}


@app.get("/api/organizer/events")
def organizer_events(request: Request, user_id: User):
    with database(request) as conn:
        return conn.execute(
            """
            SELECT e.id, e.name, e.status, e.starts_at, e.sales_start, e.sales_end, e.ends_at,
                   e.description, e.venue_id,
                   (SELECT count(*) FROM event_zones z JOIN event_seats s ON s.event_zone_id = z.id
                    WHERE z.event_id = e.id) AS seats_count
            FROM events e
            WHERE EXISTS (
                SELECT 1 FROM event_organizers eo JOIN organizer_members om USING (organizer_id)
                WHERE eo.event_id = e.id AND om.user_id = %s
            ) ORDER BY e.starts_at, e.id
            """,
            (user_id,),
        ).fetchall()


@app.post("/api/organizer/events", status_code=201)
def create_event(request: Request, user_id: User, draft: Draft):
    check_event_dates(draft)
    with database(request, user_id) as conn:
        member = conn.execute("SELECT 1 FROM organizer_members WHERE organizer_id = %s AND user_id = %s",
                              (draft.organizer_id, user_id)).fetchone()
        if member is None:
            raise HTTPException(403, "Нет доступа к организации")
        event = conn.execute(
            """
            INSERT INTO events (venue_id, name, description, sales_start, sales_end, starts_at, ends_at)
            VALUES (%s, %s, %s, %s, %s, %s, %s) RETURNING id, status
            """,
            (draft.venue_id, draft.name, draft.description, draft.sales_start, draft.sales_end, draft.starts_at, draft.ends_at),
        ).fetchone()
        conn.execute("INSERT INTO event_organizers (event_id, organizer_id) VALUES (%s, %s)",
                     (event["id"], draft.organizer_id))
    return event


@app.get("/api/organizer/events/{event_id}")
def organizer_event(request: Request, user_id: User, event_id: int):
    with database(request) as conn:
        event = conn.execute("""
            SELECT e.* FROM events e WHERE e.id = %s AND EXISTS (
                SELECT 1 FROM event_organizers eo JOIN organizer_members m USING (organizer_id)
                WHERE eo.event_id = e.id AND m.user_id = %s
            )
        """, (event_id, user_id)).fetchone()
        if not event:
            raise HTTPException(404, "Мероприятие не найдено")
        zones = conn.execute("SELECT id, name, price FROM event_zones WHERE event_id = %s ORDER BY name", (event_id,)).fetchall()
        return {**event, "zones": zones}


@app.put("/api/organizer/events/{event_id}")
def update_event(request: Request, user_id: User, event_id: int, draft: DraftFields):
    check_event_dates(draft)
    with database(request, user_id) as conn:
        original = seating.lock_draft(conn, event_id, user_id)
        if original["venue_id"] != draft.venue_id:
            conn.execute("DELETE FROM event_zones WHERE event_id = %s", (event_id,))
        return conn.execute("""
            UPDATE events SET venue_id = %s, name = %s, description = %s,
                              sales_start = %s, sales_end = %s, starts_at = %s, ends_at = %s
            WHERE id = %s RETURNING id, status
        """, (draft.venue_id, draft.name, draft.description, draft.sales_start, draft.sales_end,
              draft.starts_at, draft.ends_at, event_id)).fetchone()


@app.delete("/api/organizer/events/{event_id}")
def delete_event(request: Request, user_id: User, event_id: int):
    with database(request, user_id) as conn:
        seating.lock_draft(conn, event_id, user_id)
        conn.execute("DELETE FROM events WHERE id = %s", (event_id,))
    return {"deleted": True}


@app.put("/api/organizer/events/{event_id}/zones/{zone_id}/price")
def update_zone_price(request: Request, user_id: User, event_id: int, zone_id: int, price: ZonePrice):
    with database(request, user_id) as conn:
        seating.lock_draft(conn, event_id, user_id)
        zone = conn.execute("UPDATE event_zones SET price = %s WHERE event_id = %s AND id = %s RETURNING id, name, price",
                            (price.price, event_id, zone_id)).fetchone()
        if not zone:
            raise HTTPException(404, "Зона не найдена")
        return zone


@app.post("/api/organizer/events/{event_id}/seats/import")
def import_event_seats(request: Request, user_id: User, event_id: int,
                       csv_file: Annotated[UploadFile, File()], price: Annotated[Price, Form()]):
    content = csv_file.file.read(1_048_577)
    if len(content) > 1_048_576:
        raise HTTPException(413, "Максимальный размер файла — 1 МиБ")
    places, rejected = seating.parse_seats(content)
    with database(request, user_id) as conn:
        seating.lock_draft(conn, event_id, user_id)
        return seating.import_seats(conn, event_id, places, rejected, price)


@app.post("/api/organizer/events/{event_id}/seats/template")
def copy_event_template(request: Request, user_id: User, event_id: int, zone_price: ZonePrice):
    with database(request, user_id) as conn:
        draft = seating.lock_draft(conn, event_id, user_id)
        return seating.copy_template(conn, draft, zone_price.price)


@app.post("/api/organizer/events/{event_id}/publish")
def publish(request: Request, user_id: User, event_id: int):
    with database(request, user_id) as conn:
        conn.execute("SELECT publish_event(%s, %s)", (event_id, user_id))
    return {"id": event_id, "status": "published"}


def get_order(conn: psycopg.Connection, user_id: int, order_id: int) -> dict:
    order = conn.execute(
        "SELECT id, status, created_at, held_until FROM orders WHERE id = %s AND user_id = %s",
        (order_id, user_id),
    ).fetchone()
    if order is None:
        raise HTTPException(404, "Заказ не найден")
    places = conn.execute(
        """
        SELECT i.id, i.event_seat_id, i.status, e.name AS event, loc.zone, loc.row_no, loc.seat_no,
               i.price - i.discount AS amount, t.id AS ticket_id, t.status AS ticket_status, t.access_code
        FROM order_items i JOIN v_order_item_locations loc ON loc.order_item_id = i.id
        JOIN events e ON e.id = loc.event_id LEFT JOIN tickets t ON t.id = i.id
        WHERE i.order_id = %s ORDER BY i.id
        """,
        (order_id,),
    ).fetchall()
    payment = conn.execute(
        """
        SELECT p.id, p.status, p.provider, p.expires_at, p.cancellation_reason,
               CASE WHEN o.status = 'held' AND o.held_until > clock_timestamp()
                     AND p.status = 'pending' AND p.review_reason IS NULL THEN p.confirmation_url END AS confirmation_url,
               p.review_reason IS NOT NULL OR EXISTS (
            SELECT FROM payment_operations op WHERE op.payment_id = p.id AND op.status = 'review'
        ) AS needs_review
        FROM payments p JOIN orders o ON o.id = p.order_id WHERE p.order_id = %s ORDER BY p.id DESC LIMIT 1
        """,
        (order_id,),
    ).fetchone()
    refunds = conn.execute("SELECT id, order_item_id, amount, reason, status FROM refunds WHERE order_id = %s ORDER BY id", (order_id,)).fetchall()
    return {**order, "positions": places, "amount": sum(item["amount"] for item in places),
            "payment": payment, "refunds": refunds}


@app.post("/api/orders", status_code=201)
def book(request: Request, user_id: User, booking: Booking):
    with database(request, user_id) as conn:
        order_id = conn.execute("SELECT book_order(%s, %s, %s) AS id",
                                (user_id, booking.seat_ids, booking.promo_code)).fetchone()["id"]
        return get_order(conn, user_id, order_id)


@app.get("/api/orders")
def orders(request: Request, user_id: User, limit: Annotated[int, Query(ge=1, le=100)] = 20,
           before_id: Annotated[int | None, Query(gt=0)] = None):
    with database(request) as conn:
        if before_id is None:
            return conn.execute("SELECT id, status, created_at FROM orders WHERE user_id = %s ORDER BY id DESC LIMIT %s",
                                (user_id, limit)).fetchall()
        return conn.execute("SELECT id, status, created_at FROM orders WHERE user_id = %s AND id < %s ORDER BY id DESC LIMIT %s",
                            (user_id, before_id, limit)).fetchall()


@app.get("/api/orders/{order_id}")
def order(request: Request, user_id: User, order_id: int):
    """Для своего заказа проверьте payment.status. При pending откройте payment.confirmation_url.
    После возврата из ЮKassa запросите заказ ещё раз. При paid билеты находятся в positions."""

    with database(request) as conn:
        return get_order(conn, user_id, order_id)


@app.post("/api/orders/{order_id}/pay", status_code=202)
def pay(request: Request, user_id: User, order_id: int):
    """Поставить создание платежа в очередь. Ответ 202 содержит локальный payment_id.
    Ссылка тестового магазина появится в GET /api/orders/{order_id}."""
    checkout = request.app.state.checkout
    if not checkout and not request.app.state.payment_url:
        raise HTTPException(503, "Платёжный провайдер недоступен")
    with database(request, user_id) as conn:
        return conn.execute(
            "SELECT request_payment(%s, %s, %s, %s) AS payment_id",
            (order_id, user_id, "yookassa_test" if checkout else "emulator",
             checkout.return_url(order_id) if checkout else None),
        ).fetchone()


@app.post("/api/tickets/{ticket_id}/refund", status_code=202)
def refund(request: Request, user_id: User, ticket_id: int):
    with database(request, user_id) as conn:
        refund_id = conn.execute("SELECT request_refund(%s, %s) AS id", (ticket_id, user_id)).fetchone()["id"]
        return conn.execute("SELECT id, amount, reason, status FROM refunds WHERE id = %s", (refund_id,)).fetchone()


@app.post("/api/organizer/events/{event_id}/cancel")
def cancel(request: Request, user_id: User, event_id: int, cancellation: Cancellation):
    with database(request, user_id) as conn:
        conn.execute("SELECT cancel_event(%s, %s, %s)", (event_id, user_id, cancellation.reason))
    return {"id": event_id, "status": "cancelled"}


@app.get("/api/organizer/revenue")
def revenue(request: Request, user_id: User):
    with database(request) as conn:
        return conn.execute(
            """
            SELECT e.id, e.name, coalesce(sum(m.amount) FILTER (WHERE m.amount > 0), 0) AS charged,
                   coalesce(-sum(m.amount) FILTER (WHERE m.amount < 0), 0) AS refunded,
                   coalesce(sum(m.amount), 0) AS net_revenue
            FROM events e LEFT JOIN v_event_movements m ON m.event_id = e.id
            WHERE EXISTS (
                SELECT 1 FROM event_organizers eo JOIN organizer_members om USING (organizer_id)
                WHERE eo.event_id = e.id AND om.user_id = %s
            ) GROUP BY e.id ORDER BY e.id
            """,
            (user_id,),
        ).fetchall()


@app.get("/api/public-config")
def public_config(request: Request):
    return {"payment_mode": "yookassa_test" if request.app.state.checkout else "emulator"}


@app.get("/api/organizer/reports/{name}")
def organizer_report(request: Request, user_id: User, name: reports.Report,
                     event_id: Annotated[int | None, Query(gt=0)] = None,
                     limit: Annotated[int, Query(ge=1, le=100)] = 50,
                     offset: Annotated[int, Query(ge=0)] = 0):
    if name == "monthly_turnover" and event_id is not None:
        raise HTTPException(422, "Выберите отчёт по одному мероприятию или уберите фильтр события")
    with database(request) as conn:
        return reports.read_report(conn, name, user_id, event_id, limit, offset)

import csv
import io
from dataclasses import dataclass
from decimal import Decimal

from fastapi import HTTPException
from psycopg import Connection


@dataclass(frozen=True)
class Seat:
    line: int
    zone: str
    row_no: int | None
    seat_no: int


def positive_number(value: str) -> int:
    if not value.isascii() or not value.isdecimal() or len(value) > 10:
        raise ValueError
    number = int(value)
    if not 1 <= number <= 2_147_483_647:
        raise ValueError
    return number


def parse_seats(content: bytes) -> tuple[list[Seat], list[dict]]:
    try:
        source = io.StringIO(content.decode("utf-8-sig"), newline="")
        reader = csv.reader(source, strict=True)
        if next(reader, None) != ["zone", "row", "seat"]:
            raise HTTPException(422, "Заголовок CSV должен быть zone,row,seat")
        seats = []
        rejected = []
        seen = set()
        for fields in reader:
            if not fields:
                continue
            line = reader.line_num
            try:
                zone, row, seat = (field.strip() for field in fields)
                if not zone or len(zone) > 100 or "\0" in zone:
                    raise ValueError
                row_no = positive_number(row) if row else None
                seat_no = positive_number(seat)
            except ValueError:
                rejected.append({"line": line, "reason": "Нужны зона и положительные целые номера места и ряда, если он задан"})
                continue
            key = (zone, row_no, seat_no)
            if key in seen:
                rejected.append({"line": line, "reason": "Повтор места в файле"})
                continue
            seen.add(key)
            seats.append(Seat(line, zone, row_no, seat_no))
        return seats, rejected
    except (UnicodeDecodeError, csv.Error) as exc:
        raise HTTPException(422, "Неверная структура CSV или кодировка UTF-8") from exc


def lock_draft(db: Connection, event_id: int, user_id: int) -> dict:
    event = db.execute(
        """
        SELECT e.id, e.venue_id, e.status FROM events e
        WHERE e.id = %s AND EXISTS (
            SELECT 1 FROM event_organizers eo JOIN organizer_members om USING (organizer_id)
            WHERE eo.event_id = e.id AND om.user_id = %s
        ) FOR UPDATE
        """,
        (event_id, user_id),
    ).fetchone()
    if event is None:
        raise HTTPException(404, "Мероприятие не найдено")
    if event["status"] != "draft":
        raise HTTPException(409, "Рассадку можно изменить в черновике")
    return event


def import_seats(db: Connection, event_id: int, seats: list[Seat], rejected: list[dict], price: Decimal) -> dict:
    existing = db.execute(
        """
        SELECT z.name, s.row_no, s.seat_no FROM event_zones z
        JOIN event_seats s ON s.event_zone_id = z.id WHERE z.event_id = %s
        """,
        (event_id,),
    ).fetchall()
    places = {(item["name"], item["row_no"], item["seat_no"]) for item in existing}
    zone_has_rows = {item["name"]: item["row_no"] is not None for item in existing}
    pending = []
    already_present = 0
    for seat in seats:
        has_row = seat.row_no is not None
        if zone_has_rows.get(seat.zone, has_row) != has_row:
            rejected.append({"line": seat.line, "reason": "У всех мест зоны должен быть одинаковый формат нумерации"})
        elif (seat.zone, seat.row_no, seat.seat_no) in places:
            already_present += 1
        else:
            zone_has_rows[seat.zone] = has_row
            pending.append(seat)

    if pending:
        db.execute(
            """
            INSERT INTO event_zones (event_id, name, price)
            SELECT %s, input.name, %s FROM unnest(%s::text[]) AS input(name)
            ON CONFLICT (event_id, name) DO NOTHING
            """,
            (event_id, price, sorted({seat.zone for seat in pending})),
        )
        db.execute(
            """
            INSERT INTO event_seats (event_zone_id, row_no, seat_no)
            SELECT z.id, input.row_no, input.seat_no
            FROM unnest(%s::text[], %s::integer[], %s::integer[]) AS input(name, row_no, seat_no)
            JOIN event_zones z ON z.event_id = %s AND z.name = input.name
            """,
            ([seat.zone for seat in pending], [seat.row_no for seat in pending],
             [seat.seat_no for seat in pending], event_id),
        )
    return {"added": len(pending), "already_present": already_present,
            "rejected": sorted(rejected, key=lambda item: item["line"])}


def copy_template(db: Connection, event: dict, price: Decimal) -> dict:
    places = db.execute(
        """
        SELECT z.name, s.row_no, s.seat_no FROM venue_zones z JOIN seats s ON s.zone_id = z.id
        WHERE z.venue_id = %s ORDER BY z.id, s.row_no, s.seat_no
        """,
        (event["venue_id"],),
    ).fetchall()
    imported = [Seat(index, place["name"], place["row_no"], place["seat_no"])
                for index, place in enumerate(places, 1)]
    return import_seats(db, event["id"], imported, [], price)

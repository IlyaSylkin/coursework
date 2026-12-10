"""Список отчётов. Имена представлений и порядок сортировки заданы сервером."""
from typing import Literal

from psycopg import Connection, sql


Report = Literal["inventory", "ticket_register", "slow_sales", "refund_backlog",
                 "monthly_turnover", "zone_performance", "order_funnel", "refund_reasons"]
REPORTS = {
    "inventory": ("event_id", "zone"),
    "ticket_register": ("event_id", "ticket_id"),
    "slow_sales": ("starts_at", "event_id"),
    "refund_backlog": ("requested_at", "refund_id"),
    "monthly_turnover": ("organizer_id", "month"),
    "zone_performance": ("event_id", "revenue_rank", "zone_id"),
    "order_funnel": ("event_id",),
    "refund_reasons": ("event_id", "reason"),
}


def read_report(conn: Connection, name: Report, user_id: int, event_id: int | None, limit: int, offset: int) -> list:
    source = sql.Identifier("report_" + name)
    order = sql.SQL(", ").join(sql.Identifier(column) for column in REPORTS[name])
    if name == "monthly_turnover":
        query = sql.SQL("""
            SELECT report.* FROM {} report
            WHERE EXISTS (SELECT 1 FROM organizer_members m WHERE m.organizer_id = report.organizer_id AND m.user_id = %s)
            ORDER BY {} LIMIT %s OFFSET %s
            """).format(source, order)
        return conn.execute(query, (user_id, limit, offset)).fetchall()
    query = sql.SQL("""
        SELECT report.* FROM {} report
        WHERE EXISTS (
            SELECT 1 FROM event_organizers eo JOIN organizer_members m USING (organizer_id)
            WHERE eo.event_id = report.event_id AND m.user_id = %s
        ) {}
        ORDER BY {} LIMIT %s OFFSET %s
        """).format(source, sql.SQL("AND report.event_id = %s") if event_id is not None else sql.SQL(""), order)
    values = (user_id, event_id, limit, offset) if event_id is not None else (user_id, limit, offset)
    return conn.execute(query, values).fetchall()

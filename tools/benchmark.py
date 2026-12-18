"""Сравнение планов на отдельной учебной базе. Удаление индексов откатывается."""
import argparse
import os
from datetime import timedelta
from pathlib import Path

import psycopg
from psycopg import sql


CASES = (
    ("Заказы одного покупателя", "orders_user_idx", """
        SELECT id, status, created_at FROM orders WHERE user_id = %s ORDER BY id DESC LIMIT 20
    """),
    ("Списания за выбранные сутки", "payments_captured_date_idx", """
        SELECT loc.event_id, count(*), sum(i.price - i.discount)
        FROM payments p JOIN order_items i ON i.order_id = p.order_id
        JOIN v_order_item_locations loc ON loc.order_item_id = i.id
        WHERE p.status = 'succeeded' AND p.captured_at >= %s AND p.captured_at < %s
        GROUP BY loc.event_id ORDER BY loc.event_id
    """),
    ("Старые возвраты в обработке", "refunds_pending_age_idx", """
        SELECT id, payment_id, requested_at, amount FROM refunds WHERE status = 'pending' AND requested_at <= %s
        ORDER BY requested_at, id LIMIT 30
    """),
    ("Отчёт выручки по зонам (аналитика)", "one_capture_per_order", """
        SELECT * FROM report_zone_performance ORDER BY event_id, revenue_rank, zone_id LIMIT 50
    """),
)


def measure(conn, query, values, runs):
    explain = "EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) " + query
    conn.execute(explain, values).fetchone()  # прогрев
    plans = [conn.execute(explain, values).fetchone()[0][0] for _ in range(runs)]
    return sorted(plans, key=lambda plan: plan["Execution Time"])[runs // 2]


def nodes(plan):
    if plan.get("Relation Name") in {"orders", "payments", "refunds"} or plan.get("Index Name") in {
        index for _, index, _ in CASES
    }:
        yield plan["Node Type"] + (f" ({plan['Index Name']})" if plan.get("Index Name") else "")
    for child in plan.get("Plans", []):
        yield from nodes(child)


def render(execution):
    plan = execution["Plan"]
    paths = " + ".join(dict.fromkeys(nodes(plan)))
    hits = plan.get("Shared Hit Blocks", 0)
    reads = plan.get("Shared Read Blocks", 0)
    return f"{execution['Execution Time']:.3f} мс · {hits} hit / {reads} read · {paths}"


def run(conn, runs):
    marker, size = conn.execute("""
        SELECT EXISTS (SELECT FROM users WHERE email = 'fixture-organizer@example.test'),
               (SELECT count(*) FROM orders) + (SELECT count(*) FROM order_items)
                 + (SELECT count(*) FROM event_seats) + (SELECT count(*) FROM payments)
    """).fetchone()
    if not marker or size < 100_000:
        raise SystemExit("Нужна отдельная база с большим набором seed_scenarios.sql")
    buyer = conn.execute("SELECT user_id FROM orders GROUP BY user_id ORDER BY abs(count(*) - 10), user_id LIMIT 1").fetchone()[0]
    day = conn.execute("SELECT date_trunc('day', max(captured_at)) FROM payments WHERE status = 'succeeded'").fetchone()[0]
    cutoff = conn.execute("SELECT statement_timestamp() - interval '24 hours'").fetchone()[0]
    version = conn.execute("SHOW server_version").fetchone()[0]
    formatted_size = f"{size:,}".replace(",", " ")
    counts = conn.execute("SELECT count(*) FROM orders").fetchone()[0]
    formatted_count = f"{counts:,}".replace(",", " ")
    lines = ["# Замеры PostgreSQL", "", f"PostgreSQL {version.split()[0]}. Всего строк — {formatted_size} "
             "в event_seats, orders, order_items и payments. "
             f"Заказов {formatted_count}. Для каждого варианта чтения приведена медиана по {runs} измерениям "
             "после прогрева. Пакетная вставка измерена один раз для каждого варианта.", "",
             "<!-- table: Влияние индексов на планы и время выполнения -->", "",
             "| Запрос и индекс | Без выбранного индекса | С индексом |", "| --- | --- | --- |"]
    for (name, index, query), values in zip(CASES, [(buyer,), (day, day + timedelta(days=1)), (cutoff,), ()], strict=True):
        with conn.transaction():
            indexed = measure(conn, query, values, runs)
        with conn.transaction(force_rollback=True):
            conn.execute(sql.SQL("DROP INDEX {} ").format(sql.Identifier(index)))
            baseline = measure(conn, query, values, runs)
        lines.append(f"| {name} · `{index}` | {render(baseline)} | {render(indexed)} |")

    # Замер влияния индекса orders_user_idx на пакетную вставку 5 000 заказов.
    insert_sql = """
        INSERT INTO orders (user_id, contact_email, status, created_at, held_until)
        SELECT %s, 'bench-' || g || '@example.test', 'expired', now() - interval '1 day', now() - interval '1 day' + interval '15 minutes'
        FROM generate_series(1, 5000) AS g
    """
    with conn.transaction(force_rollback=True):
        ins_indexed = conn.execute("EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) " + insert_sql, (buyer,)).fetchone()[0][0]["Execution Time"]
    with conn.transaction(force_rollback=True):
        conn.execute("DROP INDEX orders_user_idx")
        ins_plain = conn.execute("EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) " + insert_sql, (buyer,)).fetchone()[0][0]["Execution Time"]
    lines.append(f"| Вставка 5 000 заказов (влияние на запись) · `orders_user_idx` | {ins_plain:.3f} мс (без индекса) | {ins_indexed:.3f} мс (с индексом) |")
    lines.extend(["",
        "Индекс заказов ограничивает поиск одним покупателем. Индекс по дате отбирает списания за сутки до соединения с позициями. Частичный индекс возвратов упорядочивает открытые операции для выборки первых 30 строк.",
        "",
        "Отчёт по зонам охватывает большую часть платежей. Оба плана читают их последовательно, разница времени не доказывает влияния индекса. Его уникальность нужна для защиты от повторного списания.",
        "",
        "Вставка включает обновление индекса и аудит. Для оценки устойчивого влияния индекса на запись нужны повторы. Значения hit и read взяты из корня плана. Каждый индекс удалялся отдельно с откатом транзакции.",
        "",
    ])
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runs", type=int, default=5, choices=range(3, 10, 2))
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    with psycopg.connect(os.environ["COURSEWORK_BENCHMARK_DSN"], autocommit=True) as conn:
        report = run(conn, args.runs)
    if args.output:
        args.output.write_text(report)
    else:
        print(report, end="")


if __name__ == "__main__":
    main()

"""Изолированный эмулятор авторизации, списания и возврата."""
import json
import os
import sqlite3
import uuid
from contextlib import closing
from decimal import Decimal
from typing import Annotated, Literal

from fastapi import FastAPI, Header, HTTPException
from pydantic import BaseModel, Field


app = FastAPI(title="Учебный эмулятор оплаты")


class Operation(BaseModel):
    action: Literal["authorize", "capture", "void", "refund"]
    payment_id: str = Field(min_length=1, max_length=100)
    amount: Annotated[Decimal, Field(gt=0, decimal_places=2, max_digits=14)]


def connection():
    conn = sqlite3.connect(os.environ.get("COURSEWORK_EMULATOR_DB", "/payments/ledger.sqlite"), timeout=10)
    conn.row_factory = sqlite3.Row
    conn.execute("""
        CREATE TABLE IF NOT EXISTS operations (
            action TEXT, request_key TEXT, payment_id TEXT, cents INTEGER, response TEXT,
            PRIMARY KEY (action, request_key)
        )
    """)
    conn.execute("""
        CREATE TABLE IF NOT EXISTS ledger (
            id TEXT PRIMARY KEY, cents INTEGER NOT NULL, state TEXT NOT NULL, returned INTEGER NOT NULL DEFAULT 0
        )
    """)
    return conn


@app.get("/health", summary="Проверить доступность эмулятора")
def health():
    return {"status": "ok"}


@app.post(
    "/operations",
    summary="Выполнить тестовую денежную операцию",
    response_description="ID операции и результат",
)
def operate(
    operation: Operation,
    key: Annotated[uuid.UUID, Header(alias="Idempotence-Key", description="UUID команды")],
):
    """Повтор с тем же ключом и параметрами возвращает сохранённый результат."""

    cents = int(operation.amount * 100)
    action, payment_id = operation.action, operation.payment_id
    with closing(connection()) as db, db:
        db.execute("BEGIN IMMEDIATE")
        previous = db.execute("SELECT * FROM operations WHERE action = ? AND request_key = ?", (action, str(key))).fetchone()
        if previous is not None:
            if previous["payment_id"] != payment_id or previous["cents"] != cents:
                raise HTTPException(409, "Ключ уже использован для другого запроса")
            return json.loads(previous["response"])
        entry = db.execute("SELECT * FROM ledger WHERE id = ?", (payment_id,)).fetchone()
        operation_id = payment_id
        if action == "authorize":
            if entry is not None:
                raise HTTPException(409, "Идентификатор платежа уже занят")
            db.execute("INSERT INTO ledger (id, cents, state) VALUES (?, ?, 'authorized')", (payment_id, cents))
            status = "authorized"
        elif action == "refund":
            operation_id = f"refund-{key}"
            if entry and entry["state"] == "captured" and entry["returned"] + cents <= entry["cents"]:
                db.execute("UPDATE ledger SET returned = returned + ? WHERE id = ?", (cents, payment_id))
                status = "succeeded"
            else:
                status = "canceled"
        else:
            if entry is None or entry["cents"] != cents:
                raise HTTPException(409, "Авторизация на эту сумму отсутствует")
            state = entry["state"]
            if state == "authorized":
                state = "captured" if action == "capture" else "canceled"
                db.execute("UPDATE ledger SET state = ? WHERE id = ?", (state, payment_id))
            status = "succeeded" if state == "captured" else "canceled"
        result = {"id": operation_id, "status": status}
        db.execute("INSERT INTO operations VALUES (?, ?, ?, ?, ?)",
                   (action, str(key), payment_id, cents, json.dumps(result)))
        return result

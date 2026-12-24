"""Runs the rules for stock and products, which are written in Rust (``rules/`` in the
repository), on the households in the database.

The rules need all rows of a household, apart from most of its history. ``household`` loads
them, and keeps them in memory as long as the number in ``households.change`` stays the same.
So **whatever changes a row of a household has to raise that number**: ``change`` does, and
everything else calls ``touch``. The tests check that.
"""

import json
from collections.abc import Collection, Iterable, Mapping, Sequence
from datetime import date, datetime
from typing import Any
from uuid import UUID, uuid4

from sqlalchemy import (
    JSON,
    Column,
    ColumnElement,
    Connection,
    Date,
    Table,
    Uuid,
    delete,
    insert,
    or_,
    select,
    update,
)
from tinkeeper_rules import Household, Refused

from tinkeeper import kept
from tinkeeper.barcodes import normalise
from tinkeeper.clock import now
from tinkeeper.db import changed_households, is_writing, transaction
from tinkeeper.errors import ErrorCode, LocationInUse, TinkeeperError
from tinkeeper.models import ParentDetail
from tinkeeper.openfoodfacts import SOURCE, to_product_info
from tinkeeper.receipt_marks import put_in_receipt_line, reopen_receipt_line
from tinkeeper.schema import (
    ALL_HOUSEHOLDS,
    WITH_DELETED,
    UtcDateTime,
    barcodes,
    commands,
    event_changes,
    events,
    ever_in_household,
    gone,
    households,
    in_household,
    inbox,
    locations,
    lots,
    parents,
    product_edits,
    products,
    source_records,
    users,
)

type Json = dict[str, Any]

_TABLES = {
    "location": locations,
    "parent": parents,
    "product": products,
    "lot": lots,
    "inbox": inbox,
}
"""By their names in the rules. Events and what is gone are stored in their own way."""


# Reading


def household(db: Connection, household_id: UUID) -> Household:
    """Without its history, see ``with_events``."""
    while True:
        number = _number(db, household_id)
        found = changed_households(db).get(household_id) or kept.get(db.engine, household_id)
        if found is not None and found.change == number:
            return found
        loaded = Household.load(_write(_rows(db, household_id)), number)
        # Somebody can have changed it meanwhile, with a database that lets them.
        if _number(db, household_id) == number:
            _keep(db, household_id, loaded)
            return loaded


def _number(db: Connection, household_id: UUID, *, hold: bool = False) -> int:
    this = select(households.c.change).where(households.c.id == household_id)
    number = db.scalar(this.with_for_update() if hold else this)
    if number is None:
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This household does not exist")
    return number


def _keep(db: Connection, household_id: UUID, loaded: Household) -> None:
    if is_writing(db):
        changed_households(db)[household_id] = loaded
    else:
        kept.put(db.engine, {household_id: loaded})


def _rows(db: Connection, household_id: UUID) -> list[Json]:
    def all_of(table: Table) -> Iterable[Json]:
        query = select(table).where(ever_in_household(table, household_id))
        return (dict(row) for row in db.execute(query.execution_options(**WITH_DELETED)).mappings())

    barcodes_of: dict[UUID, list[Json]] = {}
    for row in sorted(all_of(barcodes), key=lambda row: row["position"]):
        barcodes_of.setdefault(row["product_id"], []).append(row)
    edits_of: dict[UUID, Json] = {}
    for row in all_of(product_edits):
        edits_of.setdefault(row["product_id"], {})[row["field"]] = row["value"]
    waiting = list(all_of(inbox))
    codes = {barcode["code"] for owned in barcodes_of.values() for barcode in owned}

    return [
        *(_row("user", row) for row in all_of(users)),
        *(_row("location", row) for row in all_of(locations)),
        *(_row("parent", row | {"minimum": _minimum(row)}) for row in all_of(parents)),
        *records(db, codes | {item["code"] for item in waiting}),
        *(
            _row("product", row | _of_product(barcodes_of.get(row["id"]), edits_of.get(row["id"])))
            for row in all_of(products)
        ),
        *(_row("lot", row | {"weight": row["weight"] or None}) for row in all_of(lots)),
        *(_row("inbox", row) for row in waiting),
        *(_row("gone", row) for row in all_of(gone)),
    ]


def _row(table: str, row: Json) -> Json:
    return {"table": table, "row": row}


def _minimum(row: Json) -> Json | None:
    unit = row["minimum_unit"]
    return None if unit is None else {"value": row["minimum_value"], "unit": unit}


def _of_product(owned: list[Json] | None, edits: Json | None) -> Json:
    edits = edits or {}
    return {
        "barcodes": owned or [],
        "edits": {field: value for field, value in edits.items() if value is not None},
        "cleared": [field for field, value in edits.items() if value is None],
    }


def records(db: Connection, codes: Collection[str]) -> list[Json]:
    """What Open Food Facts says about barcodes, as rows for the rules. Those that it does not
    know have no ``info``, and those that nobody has asked about are not there."""
    rows = db.execute(
        select(source_records.c.code, source_records.c.payload).where(
            source_records.c.source == SOURCE, source_records.c.code.in_(codes)
        )
    )
    return [
        _row(
            "record",
            {
                "code": row.code,
                "info": None
                if row.payload is None
                else to_product_info(row.code, row.payload).model_dump(mode="json"),
            },
        )
        for row in rows
    ]


def with_events(
    db: Connection, household_id: UUID, home: Household, event_ids: Collection[UUID]
) -> Household:
    """Also has these events, those that they undo, and those that undo them."""
    here = in_household(events, household_id)
    undone = select(events.c.undoes).where(
        here, events.c.id.in_(event_ids), events.c.undoes.is_not(None)
    )
    related = or_(
        events.c.id.in_(event_ids), events.c.undoes.in_(event_ids), events.c.id.in_(undone)
    )
    found = db.execute(select(events).where(here, related)).mappings().all()
    if not found:
        return home
    changes_of: dict[UUID, list[Json]] = {}
    for row in db.execute(
        select(event_changes).where(
            in_household(event_changes, household_id),
            event_changes.c.event_id.in_([row["id"] for row in found]),
        )
    ).mappings():
        changes_of.setdefault(row["event_id"], []).append(dict(row))
    rows = [
        _row(
            "event",
            {
                **row,
                "changes": changes_of.get(row["id"], []),
                "price": None
                if row["price"] is None
                else {"value": row["price"], "currency": row["currency"]},
                "arrived_at": row["created_at"],
                "change": row["changed"],
            },
        )
        for row in found
    ]
    return home.with_rows(_write(rows))


def parent_detail(home: Household, parent_id: UUID) -> ParentDetail:
    """Without its last event."""
    try:
        return ParentDetail.model_validate_json(home.parent_detail(str(parent_id)))
    except Refused as refused:
        raise _error(refused) from None


def _write(value: object) -> str:
    return json.dumps(value, default=_plain)


def _plain(value: object) -> str:
    return value.isoformat() if isinstance(value, date) else str(value)


# Changing


def change(
    db: Connection,
    household_id: UUID,
    *contents: Json,
    user_id: UUID | None = None,
    command_id: UUID | None = None,
) -> tuple[Household, bool]:
    """Runs commands in the format of ``api/commands.md``: all of them or none.

    Returns the household with the events that were made, and whether this was done before. That
    can only be told with a ``command_id``, which belongs to a single command.
    """
    with transaction(db):
        # From here on, everybody else waits who wants to change this household.
        _number(db, household_id, hold=True)
        home = household(db, household_id)
        event_ids = {UUID(str(c["event_id"])) for c in contents if c["type"] == "undo"}
        if command_id:
            event_ids.add(command_id)
        if event_ids:
            home = with_events(db, household_id, home, event_ids)
        # Barcodes that are new here could have been looked up before.
        if codes := {code for content in contents if (code := _code(content))}:
            home = home.with_rows(_write(records(db, codes)))

        made_at = now()
        sent = [
            {"id": command_id or uuid4(), "made_at": made_at, "content": content}
            for content in contents
        ]
        try:
            changed, result = home.apply(
                _write(sent),
                _write(_known(db, household_id, command_id)),
                str(user_id or UUID(int=0)),
                made_at.isoformat(),
            )
        except Refused as refused:
            raise _error(refused) from None
        done = json.loads(result)
        for row in done["rows"]:
            _store(db, household_id, row["table"], row["row"], changed.change)
        is_repeated = all(done["repeated"])
        if command_id and not is_repeated:
            db.execute(
                insert(commands).values(
                    household_id=household_id,
                    id=command_id,
                    user_id=user_id,
                    content=json.loads(_write(contents[0])),
                    created_at=made_at,
                )
            )
        if changed.change != home.change:
            this = households.c.id == household_id
            db.execute(update(households).where(this).values(change=changed.change))
            changed_households(db)[household_id] = changed.without_history()
        return changed, is_repeated


def _code(content: Json) -> str | None:
    barcode: Json = content.get("barcode") or content
    try:
        return normalise(barcode["code"]) if "code" in barcode else None
    except TinkeeperError:
        return None  # The rules say why.


def _known(db: Connection, household_id: UUID, command_id: UUID | None) -> list[Json]:
    if command_id is None:
        return []
    this = in_household(commands, household_id) & (commands.c.id == command_id)
    rows = db.execute(select(commands.c.id, commands.c.content).where(this))
    return [dict(row) for row in rows.mappings()]


def _error(refused: Refused) -> Exception:
    _, code, message = refused.args
    if code == "location_in_use":
        return LocationInUse(message)
    return TinkeeperError(ErrorCode(code), message)


def touch(db: Connection, household_id: UUID) -> int:
    """Within the caller's transaction, for changes that are not commands. Returns the number for
    ``changed`` in the rows."""
    this = households.c.id == household_id
    db.execute(update(households).where(this).values(change=households.c.change + 1))
    return _number(db, household_id)


def touch_all_with(db: Connection, codes: Collection[str]) -> None:
    """Like ``touch``, for every household that has one of these barcodes."""
    having = [
        select(table.c.household_id).where(table.c.code.in_(codes)) for table in (barcodes, inbox)
    ]
    db.execute(
        update(households)
        .where(or_(*(households.c.id.in_(those) for those in having)))
        .values(change=households.c.change + 1)
        .execution_options(**ALL_HOUSEHOLDS)
    )


def _store(db: Connection, household_id: UUID, name: str, row: Json, number: int) -> None:
    if name == "gone":
        table = _TABLES[row["thing"]]
        this = _this(table, household_id, row["id"])
        db.execute(delete(table).where(this).execution_options(**WITH_DELETED))
        db.execute(insert(gone).values(_values(gone, household_id, row, number)))
        return
    if name == "event":
        _store_event(db, household_id, row, number)
        return

    if name in ("location", "parent"):
        row["name_key"] = row["name"].casefold()
    if name == "parent":
        minimum = row["minimum"] or {"value": None, "unit": None}
        row |= {"minimum_value": minimum["value"], "minimum_unit": minimum["unit"]}
    if name == "lot":
        row["weight"] = row["weight"] or 0
    table = _TABLES[name]
    values = _values(table, household_id, row, number)
    this = _this(table, household_id, row["id"])
    there = update(table).where(this).values(values).execution_options(**WITH_DELETED)
    if db.execute(there).rowcount == 0:
        db.execute(insert(table).values(values))
    if name == "product":
        _store_details(db, household_id, row)


def _this(table: Table, household_id: UUID, row_id: str) -> ColumnElement[bool]:
    return ever_in_household(table, household_id) & (table.c.id == UUID(row_id))


def _store_details(db: Connection, household_id: UUID, product: Json) -> None:
    here = {"household_id": household_id, "product_id": UUID(product["id"])}
    edits = {field: value for field, value in product["edits"].items() if value is not None}
    edits |= dict.fromkeys(product["cleared"], JSON.NULL)
    new: dict[Table, Sequence[Mapping[str, Any]]] = {
        barcodes: [
            here | barcode | {"position": position}
            for position, barcode in enumerate(product["barcodes"])
        ],
        product_edits: [here | {"field": field, "value": value} for field, value in edits.items()],
    }
    for table, rows in new.items():
        of_product = table.c.product_id == here["product_id"]
        db.execute(delete(table).where(in_household(table, household_id), of_product))
        if rows:
            db.execute(insert(table), rows)


def _store_event(db: Connection, household_id: UUID, event: Json, number: int) -> None:
    price = event["price"] or {"value": None, "currency": None}
    event |= {
        "price": price["value"],
        "currency": price["currency"],
        "created_at": event["arrived_at"],
    }
    db.execute(insert(events).values(_values(events, household_id, event, number)))
    changes = [
        {
            "household_id": household_id,
            "event_id": UUID(event["id"]),
            "lot_id": UUID(change["lot_id"]),
            "delta": change["delta"],
        }
        for change in event["changes"]
    ]
    db.execute(insert(event_changes), changes)
    # The line of a receipt belongs to its "add", see "Receipts" in docs/design.md.
    if event["type"] == "add" and event.get("receipt_line_id"):
        line_id, event_id = UUID(event["receipt_line_id"]), UUID(event["id"])
        put_in_receipt_line(db, household_id, line_id, event_id, UUID(event["product_id"]))
    if event["type"] == "undo" and event.get("undoes"):
        reopen_receipt_line(db, household_id, UUID(event["undoes"]))


def _values(table: Table, household_id: UUID, row: Json, number: int) -> Json:
    known = {name: _value(column, row[name]) for name, column in table.c.items() if name in row}
    return known | {"household_id": household_id, "changed": number}


def _value(column: Column[Any], value: Any) -> Any:
    if isinstance(value, str):
        if isinstance(column.type, Uuid):
            return UUID(value)
        if isinstance(column.type, UtcDateTime):
            return datetime.fromisoformat(value)
        if isinstance(column.type, Date):
            return date.fromisoformat(value)
    return value

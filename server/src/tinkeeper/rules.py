"""Runs the rules for stock and products, which are written in Rust (``rules/`` in the
repository), on the households in the database.

The rules need all rows of a household, apart from most of its history. ``household`` loads
them, and keeps them in memory as long as the number in ``households.change`` stays the same.
So **whatever changes a row of a household has to raise that number**: ``change`` does, and
everything else calls ``touch``. The tests check that.
"""

import json
from collections.abc import Collection, Iterable, Mapping, Sequence
from dataclasses import dataclass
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
    positions,
    product_edits,
    products,
    source_records,
    users,
)

type Json = dict[str, Any]

TABLES = {
    "user": users,
    "location": locations,
    "parent": parents,
    "product": products,
    "lot": lots,
    "event": events,
    "inbox": inbox,
    "gone": gone,
}
"""By their names in the rules. All of them have ``changed``."""

_LOCATION_COMMANDS = ("create_location", "rename_location", "delete_location")


# Reading


def household(db: Connection, household_id: UUID) -> Household:
    """Without its history, see ``with_events``."""
    while True:
        number = number_of(db, household_id)
        found = changed_households(db).get(household_id) or kept.get(db.engine, household_id)
        if found is not None and found.change == number:
            return found
        loaded = Household.load(write(rows(db, household_id)), number)
        # Somebody can have changed it meanwhile, with a database that lets them.
        if number_of(db, household_id) == number:
            _keep(db, household_id, loaded)
            return loaded


def number_of(db: Connection, household_id: UUID, *, hold: bool = False) -> int:
    """That of its last change. Whoever holds it is the only one who can change the household."""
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


def rows(
    db: Connection, household_id: UUID, only: Mapping[str, Collection[UUID]] | None = None
) -> list[Json]:
    """Everything except the history, or only the rows with these ids, by the names in ``TABLES``.

    With the records of all barcodes in them.
    """

    def found(name: str, table: Table, column: str = "id") -> Iterable[Json]:
        query = select(table).where(ever_in_household(table, household_id))
        if only is not None:
            if not only.get(name):
                return ()
            query = query.where(table.c[column].in_(only[name]))
        return (dict(row) for row in db.execute(query.execution_options(**WITH_DELETED)).mappings())

    barcodes_of: dict[UUID, list[Json]] = {}
    owned = found("product", barcodes, "product_id")
    for row in sorted(owned, key=lambda row: row["position"]):
        barcodes_of.setdefault(row["product_id"], []).append(row)
    edits_of: dict[UUID, Json] = {}
    for row in found("product", product_edits, "product_id"):
        edits_of.setdefault(row["product_id"], {})[row["field"]] = row["value"]
    items = list(found("inbox", inbox))
    codes = {barcode["code"] for these in barcodes_of.values() for barcode in these}
    history = only.get("event") if only else None

    return [
        *(_row("user", row) for row in found("user", users)),
        *(_row("location", row) for row in found("location", locations)),
        *(_row("parent", row | {"minimum": _minimum(row)}) for row in found("parent", parents)),
        *records(db, codes | {item["code"] for item in items}),
        *(
            _row("product", row | _of_product(barcodes_of.get(row["id"]), edits_of.get(row["id"])))
            for row in found("product", products)
        ),
        *(_row("lot", row | {"weight": row["weight"] or None}) for row in found("lot", lots)),
        *(_events(db, household_id, events.c.id.in_(history)) if history else ()),
        *(_row("inbox", row) for row in items),
        *(_row("gone", row) for row in found("gone", gone)),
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
    found = db.execute(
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
        for row in found
    ]


def with_events(
    db: Connection, household_id: UUID, home: Household, wanted: ColumnElement[bool]
) -> Household:
    """Also has these events, those that they undo, and those that undo them."""
    here = in_household(events, household_id)
    ids = select(events.c.id).where(here, wanted)
    undone = select(events.c.undoes).where(here, wanted, events.c.undoes.is_not(None))
    related = or_(wanted, events.c.undoes.in_(ids), events.c.id.in_(undone))
    found = _events(db, household_id, related)
    return home.with_rows(write(found)) if found else home


def _events(db: Connection, household_id: UUID, wanted: ColumnElement[bool]) -> list[Json]:
    here = in_household(events, household_id)
    found = db.execute(select(events).where(here, wanted)).mappings().all()
    if not found:
        return []
    changes_of: dict[UUID, list[Json]] = {}
    for row in db.execute(
        select(event_changes).where(
            in_household(event_changes, household_id),
            event_changes.c.event_id.in_([row["id"] for row in found]),
        )
    ).mappings():
        changes_of.setdefault(row["event_id"], []).append(dict(row))
    return [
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


def parent_detail(home: Household, parent_id: UUID) -> ParentDetail:
    """Without its last event."""
    try:
        return ParentDetail.model_validate_json(home.parent_detail(str(parent_id)))
    except Refused as refused:
        raise _error(refused) from None


def write(value: object) -> str:
    """As JSON for the rules."""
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
        number_of(db, household_id, hold=True)
        home = household(db, household_id)
        event_ids = {UUID(str(c["event_id"])) for c in contents if c["type"] == "undo"}
        if command_id:
            event_ids.add(command_id)
        if event_ids:
            home = with_events(db, household_id, home, events.c.id.in_(event_ids))
        home = _with_new_barcodes(db, home, contents)

        made_at = now()
        sent = [
            {"id": command_id or uuid4(), "made_at": made_at, "content": content}
            for content in contents
        ]
        try:
            changed, result = home.apply(
                write(sent),
                write(_known(db, household_id, {command_id} if command_id else set())),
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
                    content=json.loads(write(contents[0])),
                    made_at=made_at,
                    created_at=made_at,
                )
            )
        _finish(db, household_id, home, changed)
        return changed, is_repeated


@dataclass(frozen=True)
class Refusal:
    """Why a command of a phone was not done."""

    code: ErrorCode
    message: str


def answer(
    db: Connection, household_id: UUID, user_id: UUID, device_id: UUID, command: Json
) -> Refusal | None:
    """Runs one command of a phone, which may be old: what is clear is done, although others have
    changed something meanwhile, see "Changes that overlap" in ``docs/plans/local-mode.md``.

    What came out is stored, also a refusal, and is the same whenever it is sent again.
    Raises ``NotUnderstood`` if the command is from a newer app.
    """
    sent = write(command)
    with transaction(db):
        number_of(db, household_id, hold=True)
        home = household(db, household_id)
        ids = {UUID(needed) for needed in json.loads(home.needed(sent))["ids"]}
        home = _with_history(db, household_id, home, command, ids)
        home = _with_new_barcodes(db, home, [command["content"]])
        known = write(_known(db, household_id, ids))
        arrived = now()
        changed, result = home.answer(
            sent, known, str(user_id), str(device_id), arrived.isoformat()
        )
        done = json.loads(result)
        refusal: Refusal | None = None
        # The rules do not know who is an administrator, nor that nobody is one in the app.
        if command["content"]["type"] in _LOCATION_COMMANDS and not done["is_repeated"]:
            refusal = Refusal(ErrorCode.NOT_ADMIN, "Locations can only be changed on the web")
        elif done["refusal"]:
            refusal = Refusal(ErrorCode(done["refusal"]["code"]), done["refusal"]["message"])
        if done["is_repeated"]:
            return refusal
        if refusal is None:
            try:
                with db.begin_nested():
                    for row in done["rows"]:
                        _store(db, household_id, row["table"], row["row"], changed.change)
            except TinkeeperError as error:  # From the line of a receipt
                refusal = Refusal(error.code, error.message)
        db.execute(
            insert(commands).values(
                household_id=household_id,
                id=UUID(command["id"]),
                user_id=user_id,
                content=command["content"],
                refusal_code=refusal and refusal.code,
                refusal_message=refusal and refusal.message,
                made_at=datetime.fromisoformat(done["made_at"]),
                created_at=arrived,
            )
        )
        if refusal is None:
            _finish(db, household_id, home, changed)
        return refusal


def _with_history(
    db: Connection, household_id: UUID, home: Household, command: Json, ids: Collection[UUID]
) -> Household:
    """With the events that ``answer`` needs, see ``Needed`` in ``household.rs``."""
    home = with_events(db, household_id, home, events.c.id.in_(ids))
    product_id = json.loads(home.needed(write(command)))["transfers_of"]
    if product_id is None:
        return home
    transfers = (
        (events.c.product_id == UUID(product_id))
        & events.c.type.in_(("move", "set_expiry", "set_weight"))
        & (events.c.changed > (command.get("seen") or 0))
    )
    return with_events(db, household_id, home, transfers)


def _finish(db: Connection, household_id: UUID, before: Household, after: Household) -> None:
    if after.change != before.change:
        this = households.c.id == household_id
        db.execute(update(households).where(this).values(change=after.change))
        _add_position(db, household_id, after.change)
        changed_households(db)[household_id] = after.without_history()


def _add_position(db: Connection, household_id: UUID, number: int) -> None:
    new = {"household_id": household_id, "change": number, "id": uuid4()}
    db.execute(insert(positions).values(new))


def _with_new_barcodes(db: Connection, home: Household, contents: Iterable[Json]) -> Household:
    """Somebody could have looked them up before."""
    codes = {code for content in contents if (code := _code(content))}
    return home.with_rows(write(records(db, codes))) if codes else home


def _code(content: Json) -> str | None:
    barcode: Json = content.get("barcode") or content
    try:
        return normalise(barcode["code"]) if "code" in barcode else None
    except TinkeeperError:
        return None  # The rules say why.


def _known(db: Connection, household_id: UUID, ids: Collection[UUID]) -> list[Json]:
    if not ids:
        return []
    these = in_household(commands, household_id) & commands.c.id.in_(ids)
    return [
        {
            "id": row.id,
            "content": row.content,
            "refusal": row.refusal_code
            and {"code": row.refusal_code, "message": row.refusal_message},
        }
        for row in db.execute(select(commands).where(these))
    ]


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
    number = number_of(db, household_id)
    _add_position(db, household_id, number)
    return number


def touch_all_with(db: Connection, codes: Collection[str]) -> None:
    """Like ``touch``, for every household that has one of these barcodes.

    What Open Food Facts says is shared, so the products and inbox items with the barcode get the
    number instead. Phones get the records of all barcodes in the rows that they get.
    """
    having = [
        select(table.c.household_id).where(table.c.code.in_(codes)) for table in (barcodes, inbox)
    ]
    touched = db.execute(
        update(households)
        .where(or_(*(households.c.id.in_(those) for those in having)))
        .values(change=households.c.change + 1)
        .returning(households.c.id, households.c.change)
        .execution_options(**ALL_HOUSEHOLDS)
    )
    for household_id, number in touched.all():
        _add_position(db, household_id, number)
        owners = select(barcodes.c.product_id).where(
            in_household(barcodes, household_id), barcodes.c.code.in_(codes)
        )
        for table, condition in (
            (products, products.c.id.in_(owners)),
            (inbox, inbox.c.code.in_(codes)),
        ):
            here = in_household(table, household_id)
            db.execute(update(table).where(here, condition).values(changed=number))


def _store(db: Connection, household_id: UUID, name: str, row: Json, number: int) -> None:
    if name == "gone":
        table = TABLES[row["thing"]]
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
    table = TABLES[name]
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
    if changes:  # Not if everything was gone already, see `short`.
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

"""A whole household as one file, and back into an empty household. ``api/export.md`` describes the
format, and ``rules/src/transfer.rs`` reads and writes it."""

import json
from collections.abc import Callable, Iterator
from datetime import date
from tempfile import TemporaryFile
from threading import Lock
from typing import Any, BinaryIO, cast
from uuid import UUID, uuid5

from sqlalchemy import Connection, delete, insert, select
from tinkeeper_rules import EXPORT_END, Refused, codes_in_file

from tinkeeper import products, rules
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import transaction
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.households import check_admin, household_name
from tinkeeper.receipt_store import same_key
from tinkeeper.rules import Json, write
from tinkeeper.schema import in_household, receipt_lines, receipt_links, receipts

_one_at_a_time = Lock()
"""A large file takes several times its size in memory, whether it is read or written."""


def export(db: Connection, settings: Settings, household_id: UUID) -> BinaryIO:
    """Everything except who may sign in, as a file without a name, which is gone once it is closed.

    It is in the data folder, because /tmp takes memory in the container. Sending each part as it
    comes would keep a snapshot of the database open for as long as a slow connection takes.
    """
    file = TemporaryFile(dir=settings.data_dir)  # noqa: SIM115 - closed once it is sent
    try:
        with _one_at_a_time:
            for part in _export(db, household_id):
                file.write(part.encode())
        file.seek(0)
    except BaseException:
        file.close()
        raise
    finally:
        db.rollback()
    return cast(BinaryIO, file)


def _export(db: Connection, household_id: UUID) -> Iterator[str]:
    """In parts, as the history can be long."""
    home = rules.household(db, household_id)
    lines_of: dict[UUID, list[Json]] = {}
    here = in_household(receipt_lines, household_id)
    lines = db.execute(select(receipt_lines).where(here).order_by(receipt_lines.c.position))
    for line in lines.mappings():
        lines_of.setdefault(line["receipt_id"], []).append(dict(line))
    here = in_household(receipts, household_id)
    read = db.execute(select(receipts).where(here).order_by(receipts.c.created_at, receipts.c.id))
    here = in_household(receipt_links, household_id)
    links = db.execute(select(receipt_links).where(here).order_by(receipt_links.c.key))
    about = {
        "household": household_name(db, household_id),
        "exported_at": now(),
        "receipts": [
            {**row, "person_id": row["user_id"], "lines": lines_of.get(row["id"], [])}
            for row in read.mappings()
        ],
        "receipt_links": [dict(row) for row in links.mappings()],
    }
    yield home.export_start(write(about))
    for index, rows in enumerate(rules.history(db, household_id)):
        yield home.export_history(rows, index == 0)
    yield EXPORT_END


def import_file(
    db: Connection,
    settings: Settings,
    household_id: UUID,
    user_id: UUID,
    file: BinaryIO,
    form_id: UUID,
) -> None:
    """All of it, or nothing. Sent again with the same ``form_id``, nothing changes."""
    with _one_at_a_time:
        try:
            text = file.read().decode("utf-8-sig")
        except UnicodeDecodeError:
            message = "This is not a file that Tinkeeper has exported"
            raise TinkeeperError(ErrorCode.INVALID_REQUEST, message) from None
        codes = _unless_refused(lambda: codes_in_file(text))
        products.use_copy(db, settings, codes)
        with transaction(db):
            check_admin(db, household_id, user_id)
            home = rules.household(db, household_id)
            home = home.with_rows(write(rules.records(db, codes)))
            # Two households never get the same ids, not even of people.
            seed = str(uuid5(household_id, form_id.bytes))
            result, parts = _unless_refused(
                lambda: home.import_file(text, seed, str(user_id), now().isoformat())
            )
            done = json.loads(result)
            if not done["is_repeated"]:
                number = rules.touch(db, household_id, by=done["change"] - home.change)
                for rows in parts:
                    rules.store_new(db, household_id, json.loads(rows), number)
                _store_receipts(db, household_id, done["receipts"], done["receipt_links"])


def _unless_refused[T](run: Callable[[], T]) -> T:
    try:
        return run()
    except Refused as refused:
        _, code, message = refused.args
        raise TinkeeperError(ErrorCode(code), f"{message}.") from None


def _store_receipts(db: Connection, household_id: UUID, new: list[Json], links: list[Json]) -> None:
    # Of receipts that were read before everything in the household was deleted
    known = select(receipts.c.same_key).where(in_household(receipts, household_id))
    keys: set[str | None] = set(db.scalars(known))
    rows: list[Json] = []
    lines: list[Json] = []
    for receipt in new:
        day = date.fromisoformat(receipt["date"]) if receipt.get("date") else None
        key = same_key(receipt.get("chain"), day, receipt.get("time"), receipt.get("number"))
        rows.append(
            rules.values(receipts, household_id, receipt)
            | {
                "chain": receipt.get("chain"),
                "date": day,
                "time": receipt.get("time"),
                "number": receipt.get("number"),
                "total": receipt.get("total"),
                "user_id": UUID(receipt["person_id"]),
                "same_key": None if key in keys else key,
            }
        )
        keys.add(key)
        for position, line in enumerate(receipt["lines"]):
            optional: dict[str, Any] = dict.fromkeys(("unit_price", "grams", "event_id"))
            place = {"receipt_id": rows[-1]["id"], "position": position}
            stored = rules.values(receipt_lines, household_id, optional | line)
            lines.append(stored | place)
    if rows:
        db.execute(insert(receipts), rows)
    if lines:
        db.execute(insert(receipt_lines), lines)
    # Those that are there can only lead to products that were deleted.
    db.execute(delete(receipt_links).where(in_household(receipt_links, household_id)))
    if links:
        stored = [rules.values(receipt_links, household_id, link) for link in links]
        db.execute(insert(receipt_links), stored)

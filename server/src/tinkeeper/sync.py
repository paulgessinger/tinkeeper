"""Syncing with phones: their commands come in, and what has changed goes out.

The number of the household is the position: every row has the number of its last change. See
"Syncing" in ``api/README.md`` and in ``docs/plans/local-mode.md``.
"""

import json
import time
from collections.abc import Generator
from contextlib import contextmanager
from threading import Lock
from typing import Any
from uuid import UUID

from fastapi import HTTPException, status
from sqlalchemy import ColumnElement, Connection, Table, literal, select, true, union_all
from tinkeeper_rules import NotUnderstood, only_known

from tinkeeper import rules
from tinkeeper.auth import SignedIn
from tinkeeper.models import (
    SyncAnswer,
    SyncPlace,
    SyncPosition,
    SyncRefusal,
    SyncRequest,
    SyncResult,
)
from tinkeeper.rules import TABLES
from tinkeeper.schema import WITH_DELETED, ever_in_household, positions

ROWS = 1000
"""In one answer, without the records of Open Food Facts that belong to them."""

SECONDS = 5.0
"""How long one request may go on with the next command. The phone sends the others again."""

_lock = Lock()
_syncing: set[UUID] = set()


def sync(db: Connection, session: SignedIn, request: SyncRequest) -> SyncAnswer:
    with _one_at_a_time(session.session_id):
        results, needs_update = _answer_all(db, session, request.commands)
        db.rollback()  # What was read before is old by now.
        rows, position, starts_over = _changes(db, session.household_id, request.position)
    return SyncAnswer(
        results=results,
        needs_update=needs_update,
        starts_over=starts_over,
        rows=rows,
        position=position,
        user_id=session.user.id,
        device_id=session.session_id,
    )


@contextmanager
def _one_at_a_time(session_id: UUID) -> Generator[None]:
    """One phone could keep all threads of the server busy otherwise."""
    with _lock:
        if session_id in _syncing:
            raise HTTPException(
                status.HTTP_429_TOO_MANY_REQUESTS,
                "This phone is syncing already",
                {"Retry-After": str(int(SECONDS))},
            )
        _syncing.add(session_id)
    try:
        yield
    finally:
        with _lock:
            _syncing.discard(session_id)


def _answer_all(
    db: Connection, session: SignedIn, commands: list[dict[str, Any]]
) -> tuple[list[SyncResult], bool]:
    """Also whether it stopped at one from a newer app."""
    results: list[SyncResult] = []
    until = time.monotonic() + SECONDS
    for command in commands:
        if results and time.monotonic() >= until:
            break
        try:
            refusal = rules.answer(
                db, session.household_id, session.user.id, session.session_id, command
            )
        except NotUnderstood:
            return results, True
        refused = refusal and SyncRefusal(code=refusal.code, message=refusal.message)
        results.append(SyncResult(id=UUID(command["id"]), refusal=refused))
    return results, False


def _changes(
    db: Connection, household_id: UUID, position: SyncPosition | None
) -> tuple[list[dict[str, Any]], SyncPosition, bool]:
    """The next rows, the position after them, and whether they start from the beginning."""
    if position is not None and not _is_known(db, household_id, position):
        position = None  # The database was replaced by a backup.
    while True:
        number = rules.number_of(db, household_id)
        places = _places(db, household_id, position)
        after = places[ROWS - 1] if len(places) > ROWS else None
        ids: dict[str, list[UUID]] = {}
        for place in places[:ROWS]:
            ids.setdefault(place.table, []).append(place.id)
        rows = rules.rows(db, household_id, ids)
        new = SyncPosition(change=number, id=_id_of(db, household_id, number), after=after)
        # As in `rules.household`
        if rules.number_of(db, household_id) == number:
            return json.loads(only_known(rules.write(rows))), new, position is None


def _id_of(db: Connection, household_id: UUID, number: int) -> UUID | None:
    here = positions.c.household_id == household_id
    return db.scalar(select(positions.c.id).where(here, positions.c.change == number))


def _is_known(db: Connection, household_id: UUID, position: SyncPosition) -> bool:
    if position.change == 0:
        return position.id is None
    return position.id is not None and position.id == _id_of(db, household_id, position.change)


def _places(db: Connection, household_id: UUID, position: SyncPosition | None) -> list[SyncPlace]:
    """Of the rows to send, in the order in which they changed last, and one more than fit.

    What changes while a phone gets one part after the other is sent at the end, maybe again. So
    once there are no more, the phone has everything as it is at that moment.
    """
    queries = [
        select(literal(name).label("name"), table.c.changed, table.c.id)
        .where(ever_in_household(table, household_id), _is_after(position, name, table))
        .execution_options(**WITH_DELETED)
        for name, table in TABLES.items()
    ]
    found = union_all(*queries).order_by("changed", "name", "id").limit(ROWS + 1)
    return [
        SyncPlace(change=row.changed, table=row.name, id=row.id)
        for row in db.execute(found.execution_options(**WITH_DELETED))
    ]


def _is_after(position: SyncPosition | None, name: str, table: Table) -> ColumnElement[bool]:
    if position is None:
        return true()
    if (last := position.after) is None:
        return table.c.changed > position.change
    if name < last.table:
        return table.c.changed > last.change
    if name > last.table:
        return table.c.changed >= last.change
    rest = (table.c.changed == last.change) & (table.c.id > last.id)
    return (table.c.changed > last.change) | rest

"""What administrators see and change on the settings page."""

from collections import defaultdict
from collections.abc import Sequence
from dataclasses import dataclass
from datetime import datetime
from uuid import UUID

from sqlalchemy import Connection, delete, func, select, update
from sqlalchemy.exc import IntegrityError

from tinkeeper import openfoodfacts
from tinkeeper.clock import now
from tinkeeper.db import transaction
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.models import User
from tinkeeper.names import fold
from tinkeeper.schema import (
    inbox,
    locations,
    login_codes,
    lots,
    parents,
    sessions,
    source_records,
    users,
)


class LocationInUse(Exception):
    """The message is for people. The API cannot delete locations, so there is no error code."""


@dataclass(frozen=True)
class LocationUse:
    id: UUID
    name: str
    items: int
    default_of: int
    """Parent products with this default location."""
    in_history: bool
    """Something was here once, or is waiting in the inbox."""

    @property
    def reasons(self) -> list[str]:
        """Why it cannot be deleted. Empty if it can."""
        reasons: list[str] = []
        if self.items:
            reasons.append(_counted(self.items, "item") + " here")
        if self.default_of:
            reasons.append("default of " + _counted(self.default_of, "parent product"))
        if self.in_history and not self.items:
            reasons.append("part of the history")
        return reasons


def _counted(number: int, noun: str) -> str:
    return f"{number} {noun}" if number == 1 else f"{number} {noun}s"


def list_locations(db: Connection) -> list[LocationUse]:
    """By name."""
    items = {
        row.location_id: row.items
        for row in db.execute(
            select(lots.c.location_id, func.sum(lots.c.count).label("items")).group_by(
                lots.c.location_id
            )
        )
    }
    default_of = {
        row.default_location_id: row.parents
        for row in db.execute(
            select(parents.c.default_location_id, func.count().label("parents")).group_by(
                parents.c.default_location_id
            )
        )
    }
    scanned = set(db.scalars(select(inbox.c.location_id).distinct()))
    return [
        LocationUse(
            id=row.id,
            name=row.name,
            items=items.get(row.id, 0),
            default_of=default_of.get(row.id, 0),
            in_history=row.id in items or row.id in scanned,
        )
        for row in sorted(db.execute(select(locations)), key=lambda row: fold(row.name))
    ]


def rename_location(db: Connection, location_id: UUID, name: str) -> None:
    key = name.casefold()
    with transaction(db):
        try:
            with db.begin_nested():
                renamed = db.execute(
                    update(locations)
                    .where(locations.c.id == location_id)
                    .values(name=name, name_key=key)
                )
        except IntegrityError:
            if db.execute(select(locations.c.id).where(locations.c.name_key == key)).first():
                raise TinkeeperError(ErrorCode.NAME_TAKEN, f"“{name}” exists already") from None
            raise
        if renamed.rowcount != 1:
            _no_location()


def delete_location(db: Connection, location_id: UUID) -> None:
    """The foreign keys decide whether it is in use, so nothing can be added meanwhile."""
    with transaction(db):
        try:
            with db.begin_nested():
                deleted = db.execute(delete(locations).where(locations.c.id == location_id))
        except IntegrityError:
            for location in list_locations(db):
                if location.id == location_id and location.reasons:
                    raise LocationInUse(
                        f"“{location.name}” cannot be deleted: {', '.join(location.reasons)}"
                    ) from None
            raise
        if deleted.rowcount != 1:
            _no_location()


def _no_location() -> None:
    raise TinkeeperError(ErrorCode.NOT_FOUND, "This location does not exist")


@dataclass(frozen=True)
class UserAccess:
    user: User
    last_sign_in: datetime | None
    """Only known while the session is stored. It is deleted by signing out or expiring."""
    web_sessions: int
    app_sessions: int


def list_users(db: Connection) -> list[UserAccess]:
    """By name."""
    sessions_of: defaultdict[UUID, list[tuple[str, datetime, datetime]]] = defaultdict(list)
    for row in db.execute(select(sessions)):
        sessions_of[row.user_id].append((row.kind, row.created_at, row.expires_at))
    current = now()

    def active(stored: Sequence[tuple[str, datetime, datetime]], kind: str) -> int:
        return sum(1 for found, _, expires_at in stored if found == kind and expires_at > current)

    return [
        UserAccess(
            user=User(id=row.id, name=row.name, is_admin=row.is_admin),
            last_sign_in=max(
                (created_at for _, created_at, _ in sessions_of[row.id]), default=None
            ),
            web_sessions=active(sessions_of[row.id], "web"),
            app_sessions=active(sessions_of[row.id], "app"),
        )
        for row in sorted(db.execute(select(users)), key=lambda row: (fold(row.name), row.id))
    ]


def end_sessions(db: Connection, user_id: UUID) -> None:
    """Also of a login that the app has not finished yet."""
    with transaction(db):
        if db.execute(select(users.c.id).where(users.c.id == user_id)).first() is None:
            raise TinkeeperError(ErrorCode.NOT_FOUND, "This user does not exist")
        for table in (sessions, login_codes):
            db.execute(delete(table).where(table.c.user_id == user_id))


def count_source_records(db: Connection) -> int:
    """Without the barcodes that Open Food Facts did not know."""
    return db.execute(
        select(func.count())
        .select_from(source_records)
        .where(
            source_records.c.source == openfoodfacts.SOURCE,
            source_records.c.payload.is_not(None),
        )
    ).scalar_one()

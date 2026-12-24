"""What administrators see and change on the web."""

from collections import defaultdict
from collections.abc import Sequence
from dataclasses import dataclass
from datetime import datetime
from uuid import UUID

from sqlalchemy import ColumnElement, Connection, delete, func, or_, select, update
from sqlalchemy.exc import IntegrityError

from tinkeeper import openfoodfacts
from tinkeeper.clock import now
from tinkeeper.db import transaction
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.households import check_admin
from tinkeeper.models import User
from tinkeeper.names import fold
from tinkeeper.schema import (
    ALL_HOUSEHOLDS,
    WITH_DELETED,
    dev_users,
    ever_in_household,
    households,
    in_household,
    inbox,
    invites,
    locations,
    login_codes,
    lots,
    metadata,
    one,
    parents,
    passkeys,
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


def list_locations(db: Connection, household_id: UUID) -> list[LocationUse]:
    """By name."""
    items = {
        row.location_id: row.items
        for row in db.execute(
            select(lots.c.location_id, func.sum(lots.c.count).label("items"))
            .where(in_household(lots, household_id))
            .group_by(lots.c.location_id)
        )
    }
    default_of = {
        row.default_location_id: row.parents
        for row in db.execute(
            select(parents.c.default_location_id, func.count().label("parents"))
            .where(in_household(parents, household_id))
            .group_by(parents.c.default_location_id)
        )
    }
    here = in_household(inbox, household_id)
    scanned = set(db.scalars(select(inbox.c.location_id).where(here).distinct()))
    rows = db.execute(select(locations).where(in_household(locations, household_id)))
    return [
        LocationUse(
            id=row.id,
            name=row.name,
            items=items.get(row.id, 0),
            default_of=default_of.get(row.id, 0),
            in_history=row.id in items or row.id in scanned,
        )
        for row in sorted(rows, key=lambda row: fold(row.name))
    ]


def rename_location(db: Connection, household_id: UUID, location_id: UUID, name: str) -> None:
    key = name.casefold()
    with transaction(db):
        try:
            with db.begin_nested():
                renamed = db.execute(
                    update(locations)
                    .where(one(locations, household_id, location_id))
                    .values(name=name, name_key=key)
                )
        except IntegrityError:
            same = in_household(locations, household_id) & (locations.c.name_key == key)
            if db.execute(select(locations.c.id).where(same)).first():
                raise TinkeeperError(ErrorCode.NAME_TAKEN, f"“{name}” exists already") from None
            raise
        if renamed.rowcount != 1:
            _no_location()


def delete_location(db: Connection, household_id: UUID, location_id: UUID) -> None:
    """The foreign keys decide whether it is in use, so nothing can be added meanwhile."""
    with transaction(db):
        try:
            with db.begin_nested():
                deleted = db.execute(
                    delete(locations).where(one(locations, household_id, location_id))
                )
        except IntegrityError:
            for location in list_locations(db, household_id):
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
    is_server_admin: bool
    last_sign_in: datetime | None
    """Only known while the session is stored. It is deleted by signing out or expiring."""
    web_sessions: int
    app_sessions: int


def list_users(db: Connection, household_id: UUID) -> list[UserAccess]:
    """By name."""
    sessions_of: defaultdict[UUID, list[tuple[str, datetime, datetime]]] = defaultdict(list)
    of_household = in_household(users, household_id)
    for row in db.execute(select(sessions).join_from(sessions, users).where(of_household)):
        sessions_of[row.user_id].append((row.kind, row.created_at, row.expires_at))
    current = now()

    def active(stored: Sequence[tuple[str, datetime, datetime]], kind: str) -> int:
        return sum(1 for found, _, expires_at in stored if found == kind and expires_at > current)

    return [
        UserAccess(
            user=User(id=row.id, name=row.name, is_admin=row.is_admin),
            is_server_admin=row.is_server_admin,
            last_sign_in=max(
                (created_at for _, created_at, _ in sessions_of[row.id]), default=None
            ),
            web_sessions=active(sessions_of[row.id], "web"),
            app_sessions=active(sessions_of[row.id], "app"),
        )
        for row in sorted(
            db.execute(select(users).where(of_household, users.c.removed_at.is_(None))),
            key=lambda row: (fold(row.name), row.id),
        )
    ]


def end_sessions(db: Connection, household_id: UUID, user_id: UUID) -> None:
    """Also of a login that the app has not finished yet."""
    with transaction(db):
        if db.execute(select(users.c.id).where(_member(household_id, user_id))).first() is None:
            raise _no_user()
        for table in (sessions, login_codes):
            db.execute(delete(table).where(table.c.user_id == user_id))


def set_admin(
    db: Connection, household_id: UUID, user_id: UUID, is_admin: bool, *, by: UUID
) -> None:
    """The last administrator has to stay one."""
    member = _member(household_id, user_id)
    with transaction(db):
        check_admin(db, household_id, by)
        if is_admin:
            changed = db.execute(update(users).where(member).values(is_admin=True))
        else:
            allowed = _is_not_the_last(household_id, user_id)
            changed = db.execute(update(users).where(member, allowed).values(is_admin=False))
            # Links that they made and that nobody has used yet
            theirs = invites.c.created_by == user_id
            db.execute(delete(invites).where(in_household(invites, household_id), theirs))
        if changed.rowcount != 1:
            raise _why_not(db, household_id, user_id)


def remove_user(db: Connection, household_id: UUID, user_id: UUID, *, by: UUID) -> None:
    """They lose all access. Their name stays, because it is in the history.

    Not an administrator of the server, who would lose that as well.
    """
    allowed = _is_not_the_last(household_id, user_id)
    with transaction(db):
        check_admin(db, household_id, by)
        removed = db.execute(
            update(users)
            .where(_member(household_id, user_id), allowed, users.c.is_server_admin.is_(False))
            .values(removed_at=now(), is_admin=False)
        )
        if removed.rowcount != 1:
            raise _why_not(db, household_id, user_id)
        for table in (sessions, login_codes, passkeys):
            db.execute(delete(table).where(table.c.user_id == user_id))
        this = in_household(dev_users, household_id) & (dev_users.c.user_id == user_id)
        db.execute(delete(dev_users).where(this))
        # Links for them, and those that they made, which can also be to new households
        about = or_(invites.c.user_id == user_id, invites.c.created_by == user_id)
        db.execute(delete(invites).where(about).execution_options(**ALL_HOUSEHOLDS))


def _member(household_id: UUID, user_id: UUID) -> ColumnElement[bool]:
    return one(users, household_id, user_id) & users.c.removed_at.is_(None)


def _is_not_the_last(household_id: UUID, user_id: UUID) -> ColumnElement[bool]:
    others = users.alias()
    other = select(others.c.id).where(
        in_household(others, household_id),
        others.c.id != user_id,
        others.c.is_admin,
        others.c.removed_at.is_(None),
    )
    return or_(users.c.is_admin.is_(False), other.exists())


def _why_not(db: Connection, household_id: UUID, user_id: UUID) -> TinkeeperError:
    row = db.execute(select(users).where(_member(household_id, user_id))).first()
    if row is None:
        return _no_user()
    if row.is_server_admin:
        message = (
            "This person is an administrator of the server. "
            "That has to be taken away first, with a command on the server."
        )
        return TinkeeperError(ErrorCode.INVALID_REQUEST, message)
    message = "This is the last administrator. Make someone else one first."
    return TinkeeperError(ErrorCode.INVALID_REQUEST, message)


def _no_user() -> TinkeeperError:
    return TinkeeperError(ErrorCode.NOT_FOUND, "This user does not exist")


# For the administrator of the server


@dataclass(frozen=True)
class HouseholdSummary:
    id: UUID
    name: str
    created_at: datetime
    members: int


def list_households(db: Connection) -> list[HouseholdSummary]:
    """By name."""
    members = {
        row.household_id: row.members
        for row in db.execute(
            select(users.c.household_id, func.count().label("members"))
            .where(users.c.removed_at.is_(None))
            .group_by(users.c.household_id)
            .execution_options(**ALL_HOUSEHOLDS)
        )
    }
    return [
        HouseholdSummary(row.id, row.name, row.created_at, members.get(row.id, 0))
        for row in sorted(
            db.execute(select(households)), key=lambda row: (fold(row.name), row.created_at)
        )
    ]


def delete_household(db: Connection, household_id: UUID) -> None:
    """With everything in it and everyone's access. Only backups still have it."""
    people = select(users.c.id).where(in_household(users, household_id))
    with transaction(db):
        there = in_household(users, household_id) & users.c.is_server_admin
        if db.execute(select(users.c.id).where(there)).first() is not None:
            message = "An administrator of the server lives here, so it cannot be deleted."
            raise TinkeeperError(ErrorCode.INVALID_REQUEST, message)
        # Links to other households that they made as administrators of the server
        made = delete(invites).where(invites.c.created_by.in_(people))
        db.execute(made.execution_options(**ALL_HOUSEHOLDS))
        for table in (sessions, login_codes, passkeys):
            db.execute(delete(table).where(table.c.user_id.in_(people)))
        for table in reversed(metadata.sorted_tables):
            if "household_id" in table.c:
                everything = delete(table).where(ever_in_household(table, household_id))
                db.execute(everything.execution_options(**WITH_DELETED))
        if db.execute(delete(households).where(households.c.id == household_id)).rowcount != 1:
            raise TinkeeperError(ErrorCode.NOT_FOUND, "This household does not exist")


def has_server_admin(db: Connection) -> bool:
    """Not counting the development login, which gives these rights to anyone."""
    real = users.c.is_server_admin & users.c.id.not_in(select(dev_users.c.user_id))
    statement = select(users.c.id).where(real).limit(1).execution_options(**ALL_HOUSEHOLDS)
    return db.execute(statement).first() is not None


def set_server_admin(
    db: Connection, household_id: UUID, user_id: UUID, is_server_admin: bool
) -> None:
    """Only for the command line. They have to sign in again.

    A new administrator also needs a new passkey. An administrator of their household could
    have made a link to their account at any time before, and still have a passkey for it.
    """
    with transaction(db):
        this = in_household(dev_users, household_id) & (dev_users.c.user_id == user_id)
        if is_server_admin and db.execute(select(dev_users).where(this)).first() is not None:
            message = "This user was made by the development login, where anyone can be them."
            raise TinkeeperError(ErrorCode.INVALID_REQUEST, message)
        user = db.execute(select(users).where(_member(household_id, user_id))).first()
        if user is None:
            raise _no_user()
        if user.is_server_admin == is_server_admin:
            state = "already" if is_server_admin else "not"
            message = f"This person is {state} an administrator of the server."
            raise TinkeeperError(ErrorCode.INVALID_REQUEST, message)
        who = one(users, household_id, user_id)
        db.execute(update(users).where(who).values(is_server_admin=is_server_admin))
        for table in (sessions, login_codes, *((passkeys,) if is_server_admin else ())):
            db.execute(delete(table).where(table.c.user_id == user_id))
        # Links for them, and all that they made, which can be to any household. The setup
        # link is only for a server without an administrator.
        links = or_(invites.c.user_id == user_id, invites.c.created_by == user_id)
        if is_server_admin:
            links = or_(links, invites.c.kind == "setup")
        db.execute(delete(invites).where(links).execution_options(**ALL_HOUSEHOLDS))


def household_choices(db: Connection) -> list[tuple[UUID, str]]:
    return [(household.id, household.name) for household in list_households(db)]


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

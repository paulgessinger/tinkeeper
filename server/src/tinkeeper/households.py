"""Households. Everything in one of them is invisible to all others."""

from uuid import UUID, uuid4

from sqlalchemy import Connection, insert, select, update

from tinkeeper.clock import now
from tinkeeper.db import transaction
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.schema import households, locations, one, users

DEFAULT_LOCATIONS = ("Pantry", "Cellar", "Freezer", "Fridge")


def create_household(db: Connection, name: str) -> UUID:
    """Within the caller's transaction."""
    household_id = uuid4()
    db.execute(insert(households).values(id=household_id, name=name, created_at=now()))
    db.execute(
        insert(locations),
        [
            {"household_id": household_id, "id": uuid4(), "name": n, "name_key": n.casefold()}
            for n in DEFAULT_LOCATIONS
        ],
    )
    return household_id


def check_admin(db: Connection, household_id: UUID, user_id: UUID) -> None:
    """Again, within the transaction: someone may have removed them since the request began.

    Members of one household are changed one after the other, also with a database that
    allows several writers. SQLite ignores FOR UPDATE and does not need it.
    """
    db.execute(select(households.c.id).where(households.c.id == household_id).with_for_update())
    admin = select(users.c.id).where(
        one(users, household_id, user_id), users.c.is_admin, users.c.removed_at.is_(None)
    )
    if db.execute(admin).first() is None:
        raise TinkeeperError(ErrorCode.NOT_ADMIN, "Only administrators can do this")


def household_name(db: Connection, household_id: UUID) -> str:
    return db.scalars(select(households.c.name).where(households.c.id == household_id)).one()


def rename_household(db: Connection, household_id: UUID, name: str) -> None:
    with transaction(db):
        db.execute(update(households).where(households.c.id == household_id).values(name=name))


def household_names(db: Connection) -> list[str]:
    """Of the whole server, oldest first. For the development login only."""
    return list(
        db.scalars(select(households.c.name).order_by(households.c.created_at, households.c.id))
    )

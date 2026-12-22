"""Households. Everything in one of them is invisible to all others."""

from uuid import UUID, uuid4

from sqlalchemy import Connection, insert, select, update

from tinkeeper.clock import now
from tinkeeper.db import transaction
from tinkeeper.schema import households, locations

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

import sqlite3
from datetime import date
from pathlib import Path
from uuid import uuid4

import pytest
from alembic.autogenerate import compare_metadata
from alembic.migration import MigrationContext
from sqlalchemy import Connection, create_engine, func, insert, inspect, select, text
from sqlalchemy.exc import IntegrityError, OperationalError

from tinkeeper import demo
from tinkeeper.config import Settings
from tinkeeper.db import migrate, open_database, transaction
from tinkeeper.schema import events, lots, metadata, users


def test_migrations_match_the_schema(db: Connection) -> None:
    difference = compare_metadata(MigrationContext.configure(db), metadata)
    assert difference == [], "Run `just migration`"


def test_migrations_have_the_same_checks(db: Connection) -> None:
    """Alembic does not compare them."""

    def checks(connection: Connection) -> dict[str, set[tuple[str | None, str]]]:
        found = inspect(connection)
        return {
            table: {(c["name"], c["sqltext"]) for c in found.get_check_constraints(table)}
            for table in metadata.tables
        }

    fresh = create_engine("sqlite://")
    with fresh.connect() as other:
        metadata.create_all(other)
        assert checks(db) == checks(other)
    fresh.dispose()


def test_migrating_again_changes_nothing(db: Connection, settings: Settings) -> None:
    migrate(settings.database_path)
    assert not (settings.data_dir / "backups").exists()
    assert db.execute(select(users)).one().name == "Demo"


def test_refuses_the_database_of_another_version(tmp_path: Path) -> None:
    path = tmp_path / "newer.sqlite3"
    migrate(path)
    with sqlite3.connect(path) as raw:
        raw.execute("UPDATE alembic_version SET version_num = '9999'")
    raw.close()
    with pytest.raises(RuntimeError, match="another version"):
        migrate(path)


def test_upgrades_a_database_with_stock(db: Connection, settings: Settings) -> None:
    """From the first version, which knew fewer types of events."""
    path = settings.database_path
    before = db.execute(select(func.count()).select_from(events)).scalar_one()
    db.rollback()
    with sqlite3.connect(path) as raw:
        raw.execute("PRAGMA writable_schema = ON")
        raw.execute(
            "UPDATE sqlite_schema SET sql = replace(sql, ?, '') WHERE name = 'events'",
            ("'set_expiry', ",),
        )
        raw.execute("UPDATE alembic_version SET version_num = 'households_0001'")
    raw.close()
    db.invalidate()
    db.rollback()
    migrate(path)
    assert db.execute(select(func.count()).select_from(events)).scalar_one() == before > 0
    assert db.execute(text("PRAGMA foreign_key_check")).all() == []
    db.rollback()
    test_migrations_have_the_same_checks(db)
    test_migrations_match_the_schema(db)


def test_backs_up_before_migrating(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    path = tmp_path / "old.sqlite3"
    migrate(path)

    def pretend_to_upgrade(config: object, revision: str) -> None:
        raise RuntimeError("Broken migration")

    monkeypatch.setattr("tinkeeper.db.ScriptDirectory.get_current_head", lambda self: "0002")  # pyright: ignore[reportUnknownLambdaType, reportUnknownArgumentType]
    monkeypatch.setattr("tinkeeper.db.command.upgrade", pretend_to_upgrade)
    for _ in range(2):  # As if the container was restarted
        with pytest.raises(RuntimeError, match="Broken"):
            migrate(path)
    (backup,) = (tmp_path / "backups").iterdir()
    with sqlite3.connect(backup) as raw:
        assert raw.execute("SELECT count(*) FROM households").fetchone() == (0,)
    raw.close()


@pytest.mark.parametrize("expires_on", [None, date(2027, 1, 15)])
def test_lots_are_unique(db: Connection, expires_on: date | None) -> None:
    lot = {
        "household_id": demo.HOUSEHOLD_ID,
        "product_id": demo.demo_id("Rauch Apple juice"),
        "location_id": demo.PANTRY,
        "expires_on": expires_on,
        "count": 1,
    }
    with transaction(db):
        db.execute(insert(lots).values(id=uuid4(), **lot))
    with pytest.raises(IntegrityError), transaction(db):
        db.execute(insert(lots).values(id=uuid4(), **lot))


def test_only_one_transaction_at_a_time(db: Connection, settings: Settings) -> None:
    """Whatever was read inside a transaction stays true until it ends."""
    engine = open_database(settings.database_path)
    with engine.connect() as other, transaction(db):
        other.execute(text("PRAGMA busy_timeout = 0"))
        with pytest.raises(OperationalError, match="locked"), transaction(other):
            pass
    engine.dispose()

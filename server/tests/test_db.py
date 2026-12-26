import sqlite3
from datetime import date, timedelta
from pathlib import Path
from typing import Any
from uuid import UUID, uuid4

import pytest
from alembic import command
from alembic.autogenerate import compare_metadata
from alembic.migration import MigrationContext
from conftest import TODAY, lot_of
from sqlalchemy import (
    Column,
    Connection,
    MetaData,
    String,
    Table,
    create_engine,
    insert,
    inspect,
    select,
    text,
    true,
)
from sqlalchemy.exc import IntegrityError, OperationalError

from tinkeeper import demo
from tinkeeper.config import Settings
from tinkeeper.db import (
    _alembic_config,  # pyright: ignore[reportPrivateUsage]
    all_or_nothing,
    migrate,
    open_database,
    transaction,
)
from tinkeeper.demo import HOUSEHOLD_ID
from tinkeeper.errors import TinkeeperError
from tinkeeper.models import AddRequest, ParentCreate, TakeRequest, User
from tinkeeper.schema import (
    commands,
    event_changes,
    events,
    id_of_lot,
    locations,
    lots,
    metadata,
    parents,
    positions,
    products,
    users,
)
from tinkeeper.stock import create_parent, delete_parent, record_event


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


def test_migrations_have_the_same_columns_and_indexes(db: Connection) -> None:
    """Alembic does not compare defaults, nor which rows an index is for."""

    def described(connection: Connection) -> tuple[dict[str, Any], dict[str, str]]:
        found = inspect(connection)
        columns = {
            table: {
                c["name"]: (str(c["type"]), c["nullable"], c["default"])
                for c in found.get_columns(table)
            }
            for table in metadata.tables
        }
        indexes = connection.execute(
            text("SELECT name, sql FROM sqlite_schema WHERE type = 'index' AND sql IS NOT NULL")
        )
        return columns, {row.name: " ".join(row.sql.split()) for row in indexes}

    fresh = create_engine("sqlite://")
    with fresh.connect() as other:
        metadata.create_all(other)
        assert described(db) == described(other)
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


def old_database(db: Connection, path: Path, revision: str) -> None:
    """One of an earlier version, with everything from the demo stock that it could hold."""
    engine = open_database(path)
    with engine.connect() as old:
        config = _alembic_config()
        config.attributes["connection"] = old
        with transaction(old):
            command.upgrade(config, revision)
        with transaction(old):
            weighed = select(lots.c.id).where(lots.c.weight > 0)
            changes = select(event_changes.c.event_id).where(event_changes.c.lot_id.in_(weighed))
            left_out = {
                "lots": lots.c.id.in_(weighed),
                "events": events.c.id.in_(changes),
                "event_changes": event_changes.c.lot_id.in_(weighed),
            }
            has_random_ids = revision < "households_0005"
            had_requests = revision < "households_0007"
            ids = db.scalars(select(lots.c.id)) if has_random_ids else ()
            random_ids = {lot_id: uuid4() for lot_id in ids}
            for table in metadata.sorted_tables:
                # Tables that came later, such as those of receipts.
                if not inspect(old).has_table(table.name):
                    continue
                known = {column["name"] for column in inspect(old).get_columns(table.name)}
                query = select(*(column for column in table.c if column.name in known))
                if table.name in left_out:
                    query = query.where(~left_out[table.name])
                rows = [dict(row) for row in db.execute(query).mappings()]
                for row in rows:
                    for column in ("id", "lot_id"):
                        if row.get(column) in random_ids:
                            row[column] = random_ids[row[column]]
                    if had_requests and table is events:
                        row["request"] = "{}"
                if rows:
                    names = [column for column in table.c if column.name in rows[0]]
                    if had_requests and table is events:
                        names.append(Column("request", String))
                    old.execute(insert(Table(table.name, MetaData(), *map(_plain, names))), rows)
    engine.dispose()
    db.rollback()


def _plain(column: Column[Any]) -> Column[Any]:
    """Without the default, which could be for a column that did not exist."""
    return Column(column.name, column.type)


@pytest.mark.parametrize("revision", [f"households_{number:04}" for number in range(1, 9)])
def test_upgrades_a_database_with_stock(db: Connection, tmp_path: Path, revision: str) -> None:
    path = tmp_path / "old.sqlite3"
    old_database(db, path, revision)
    migrate(path)
    engine = open_database(path)
    with engine.connect() as upgraded:
        assert upgraded.execute(text("PRAGMA foreign_key_check")).all() == []
        test_migrations_have_the_same_checks(upgraded)
        test_migrations_match_the_schema(upgraded)
        test_migrations_have_the_same_columns_and_indexes(upgraded)
        knew_weights = revision >= "households_0003"
        for table in (parents, products, lots, events, event_changes):
            # Without the parent products that ask for weights or amounts, which older ones
            # cannot store.
            asking = ["Duck eggs"] if knew_weights else ["Cherries", "Duck eggs"]
            is_same = table.c.name.not_in(asking) if table is parents else true()
            before = {repr(row) for row in db.execute(select(table).where(is_same))}
            after = {repr(row) for row in upgraded.execute(select(table).where(is_same))}
            assert after and after <= before, table.name
        assert set(upgraded.scalars(select(lots.c.weight))) == {0}
        assert set(upgraded.scalars(select(lots.c.left_value))) == {0}
        assert set(upgraded.scalars(select(parents.c.asks_for_amount))) == {False}
        asking = parents.c.asks_for_weight
        assert set(upgraded.scalars(select(asking))) == ({False, True} if knew_weights else {False})
        for table in (parents, products):
            assert set(upgraded.scalars(select(table.c.deleted_at))) == {None}
        upgraded.rollback()

        # What is there already still works: more of the same joins it, another weight does not.
        demo_user = User(id=demo.USER_ID, name="Demo", is_admin=False)
        for weight, count in ((None, 7), (900, 1)):
            add = AddRequest(
                type="add",
                id=uuid4(),
                product_id=demo.demo_id("Rauch Apple juice"),
                location_id=demo.CELLAR,
                expires_on=TODAY + timedelta(days=200),
                weight=weight,
                count=1,
            )
            result = record_event(upgraded, demo.HOUSEHOLD_ID, demo_user, add)
            assert [lot.count for lot in result.lots] == [count]

        # Deleting works, and the name can be used again.
        oil = demo.demo_id("Olive oil")
        lot_id = lot_of(1, 0)
        use = TakeRequest(type="use", id=uuid4(), lot_id=lot_id, count=1)
        record_event(upgraded, demo.HOUSEHOLD_ID, demo_user, use)
        delete_parent(upgraded, demo.HOUSEHOLD_ID, oil)
        again = ParentCreate(id=uuid4(), name="Olive oil", default_location_id=demo.PANTRY)
        assert create_parent(upgraded, demo.HOUSEHOLD_ID, again).name == "Olive oil"
        with pytest.raises(TinkeeperError, match="exists already"):
            create_parent(upgraded, demo.HOUSEHOLD_ID, again.model_copy(update={"id": uuid4()}))
    engine.dispose()


def test_households_get_a_position(db: Connection, tmp_path: Path) -> None:
    """Those that had a number before there were positions, and commands before refusals."""
    path = tmp_path / "old.sqlite3"
    old_database(db, path, "households_0007")
    with sqlite3.connect(path) as raw:
        raw.execute("UPDATE households SET change = 7")
        raw.execute(
            "INSERT INTO commands"
            " SELECT household_id, id, id, '{}', '2026-12-20 10:00:00' FROM users"
        )
    raw.close()
    migrate(path)
    engine = open_database(path)
    with engine.connect() as upgraded:
        position = upgraded.execute(select(positions)).one()
        assert (position.household_id, position.change) == (HOUSEHOLD_ID, 7)
        command = upgraded.execute(select(commands)).one()
        assert (command.made_at, command.refusal_code) == (command.created_at, None)
    engine.dispose()


def test_backs_up_before_migrating(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    path = tmp_path / "old.sqlite3"
    migrate(path)

    def pretend_to_upgrade(config: object, revision: str) -> None:
        raise RuntimeError("Broken migration")

    monkeypatch.setattr("alembic.script.ScriptDirectory.get_current_head", lambda self: "0002")  # pyright: ignore[reportUnknownLambdaType, reportUnknownArgumentType]
    monkeypatch.setattr("alembic.command.upgrade", pretend_to_upgrade)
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
    with transaction(db):
        db.execute(insert(lots).values(id=uuid4(), **lot, weight=500))
    with pytest.raises(IntegrityError), transaction(db):
        db.execute(insert(lots).values(id=uuid4(), **lot, weight=500))


def test_all_or_nothing(db: Connection) -> None:
    def names() -> set[str]:
        db.rollback()
        return set(db.scalars(select(locations.c.name)))

    def add(name: str) -> None:
        with transaction(db):
            db.execute(
                insert(locations).values(
                    household_id=HOUSEHOLD_ID, id=uuid4(), name=name, name_key=name.casefold()
                )
            )

    before = names()
    with pytest.raises(RuntimeError, match="stop"), all_or_nothing(db):
        add("Attic")
        raise RuntimeError("stop")
    assert names() == before
    with pytest.raises(RuntimeError, match="nested"), transaction(db):
        add("Attic")
    with all_or_nothing(db):
        add("Attic")
        with pytest.raises(IntegrityError):
            add("attic")
        add("Shed")
    assert names() == before | {"Attic", "Shed"}


def test_only_one_transaction_at_a_time(db: Connection, settings: Settings) -> None:
    """Whatever was read inside a transaction stays true until it ends."""
    engine = open_database(settings.database_path)
    with engine.connect() as other, transaction(db):
        other.execute(text("PRAGMA busy_timeout = 0"))
        with pytest.raises(OperationalError, match="locked"), transaction(other):
            pass
    engine.dispose()


def test_ids_of_lots_never_change() -> None:
    """The same as in `rules/src/rows.rs`."""
    product_id = UUID("11111111-1111-4111-8111-111111111111")
    location_id = UUID("22222222-2222-4222-8222-222222222222")
    day = date(2027, 5, 1)
    ids = [
        id_of_lot(product_id, location_id, *of) for of in ((None, None), (day, None), (day, 480))
    ]
    assert [str(lot_id) for lot_id in ids] == [
        "52614e00-23ab-5bcd-b7ce-d89d0a351b34",
        "ed9fa3b8-17f1-56dc-9d6e-fe9f733ea134",
        "d2713e47-a02a-5aae-b513-4b73d620de16",
    ]

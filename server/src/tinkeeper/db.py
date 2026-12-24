import sqlite3
import time
from collections.abc import Generator
from contextlib import contextmanager
from datetime import date, timedelta
from pathlib import Path
from tempfile import TemporaryDirectory
from uuid import UUID

from alembic import command
from alembic.config import Config
from alembic.migration import MigrationContext
from alembic.script import ScriptDirectory
from sqlalchemy import Connection, Engine, create_engine, event
from tinkeeper_rules import Household

from tinkeeper import kept

_WRITING = "tinkeeper_writing"
_JOINING = "tinkeeper_joining"
_CHANGED = "tinkeeper_changed"


def open_database(path: Path, *, foreign_keys: bool = True) -> Engine:
    # No limit: a request holds its connection while it waits for its next turn in
    # FastAPI's thread pool. If threads waited for connections in turn, neither would
    # get any further. Only a few connections are kept open.
    engine = create_engine(
        f"sqlite:///{path}", pool_size=5, max_overflow=-1, connect_args={"timeout": 10}
    )

    def on_connect(connection: sqlite3.Connection, _record: object) -> None:
        # Python must not start transactions by itself, on_begin does.
        connection.isolation_level = None
        connection.execute(f"PRAGMA foreign_keys = {'ON' if foreign_keys else 'OFF'}")
        connection.execute("PRAGMA journal_mode = WAL")
        connection.execute("PRAGMA synchronous = FULL")
        # Or what was deleted could stay in the file, and in every backup of it.
        connection.execute("PRAGMA secure_delete = ON")

    def on_begin(connection: Connection) -> None:
        writing = connection.info.get(_WRITING, False)
        connection.exec_driver_sql("BEGIN IMMEDIATE" if writing else "BEGIN")

    event.listen(engine, "connect", on_connect)
    event.listen(engine, "begin", on_begin)
    return engine


@contextmanager
def transaction(db: Connection) -> Generator[None]:
    """Every change to the database belongs in one of these.

    Reading outside of one opens a snapshot that lasts until the next ``transaction`` or
    the end of the request, so read again inside what a change depends on.
    """
    if db.info.get(_JOINING):
        before = dict(changed_households(db))
        try:
            with db.begin_nested():
                yield
        except BaseException:
            db.info[_CHANGED] = before
            raise
        return
    if db.info.get(_WRITING):
        raise RuntimeError("Transactions cannot be nested")
    db.rollback()
    db.info[_WRITING] = True
    db.info[_CHANGED] = {}
    try:
        with db.begin():
            yield
        kept.put(db.engine, changed_households(db))
    finally:
        db.info[_WRITING] = False
        db.info[_CHANGED] = {}


def changed_households(db: Connection) -> dict[UUID, Household]:
    """As this transaction has left them so far. Others get them when it is committed."""
    return db.info.setdefault(_CHANGED, {})


def is_writing(db: Connection) -> bool:
    return db.info.get(_WRITING, False)


@contextmanager
def all_or_nothing(db: Connection) -> Generator[None]:
    """For several changes that each have a ``transaction``. If one fails, none is stored."""
    with transaction(db):
        db.info[_JOINING] = True
        try:
            yield
        finally:
            db.info[_JOINING] = False


def _alembic_config() -> Config:
    config = Config()
    config.set_main_option("script_location", "tinkeeper:migrations")
    config.set_main_option("path_separator", "os")
    return config


def migrate(path: Path) -> None:
    """Bring the database up to date, or create it. An existing one is backed up first."""
    config = _alembic_config()
    script = ScriptDirectory.from_config(config)
    # Changing a table can mean replacing it, which foreign keys would prevent.
    engine = open_database(path, foreign_keys=False)
    try:
        with engine.connect() as db:
            current = MigrationContext.configure(db).get_current_revision()
            db.rollback()
            if current == script.get_current_head():
                return
            if current is not None:
                if current not in {revision.revision for revision in script.walk_revisions()}:
                    raise RuntimeError(
                        f"{path} was made by another version of Tinkeeper (schema {current})"
                    )
                _back_up(path, current)
            with transaction(db):
                config.attributes["connection"] = db
                command.upgrade(config, "head")
                broken = db.exec_driver_sql("PRAGMA foreign_key_check").all()
                if broken:
                    raise RuntimeError(f"The migration broke references: {broken[:5]}")
    finally:
        engine.dispose()


def _back_up(path: Path, revision: str) -> None:
    folder = path.parent / "backups"
    folder.mkdir(exist_ok=True)
    # One for each schema, so that a server that fails and starts again and again does not
    # fill the disk.
    copy_database(path, folder / f"{path.stem}-schema-{revision}.sqlite3")


def back_up_daily(path: Path, folder: Path, day: date, keep: timedelta) -> Path:
    """Works while the server runs. Older backups are deleted, also those of migrations.

    That is why someone who leaves is gone from the backups as well after this time.
    """
    folder.mkdir(parents=True, exist_ok=True)
    target = folder / f"{path.stem}-{day.isoformat()}.sqlite3"
    copy_database(path, target)
    oldest = time.time() - keep.total_seconds()
    for old in folder.glob(f"{path.stem}-*.sqlite3"):
        if old != target and old.stat().st_mtime < oldest:
            old.unlink()
    return target


def copy_database(path: Path, target: Path) -> None:
    """Renamed at the end, so that a good backup is never half overwritten."""
    unfinished = target.with_suffix(".unfinished")
    unfinished.unlink(missing_ok=True)
    source, copy = sqlite3.connect(path), sqlite3.connect(unfinished)
    try:
        source.backup(copy)
        # One file, without the two that belong to a database in use
        copy.execute("PRAGMA journal_mode = DELETE")
        (result,) = copy.execute("PRAGMA quick_check").fetchone()
        if result != "ok":
            raise RuntimeError(f"The backup of {path} is damaged: {result}")
    finally:
        copy.close()
        source.close()
    unfinished.replace(target)


def draft_migration(message: str) -> None:
    """Compare the schema with the existing migrations and write the difference."""
    config = _alembic_config()
    number = len(list(ScriptDirectory.from_config(config).walk_revisions())) + 1
    with TemporaryDirectory() as folder:
        path = Path(folder) / "empty.sqlite3"
        migrate(path)
        engine = open_database(path)
        with engine.connect() as db:
            config.attributes["connection"] = db
            command.revision(config, message, autogenerate=True, rev_id=f"{number:04}")
        engine.dispose()

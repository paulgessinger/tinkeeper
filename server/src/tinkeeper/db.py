import sqlite3
from collections.abc import Generator
from contextlib import contextmanager
from importlib import resources
from pathlib import Path


def connect(path: Path) -> sqlite3.Connection:
    # FastAPI may open and use a request's connection in different worker threads,
    # but never in two at the same time.
    db = sqlite3.connect(path, autocommit=True, check_same_thread=False, timeout=10)
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA foreign_keys = ON")
    db.execute("PRAGMA journal_mode = WAL")
    db.execute("PRAGMA synchronous = FULL")
    return db


@contextmanager
def transaction(db: sqlite3.Connection) -> Generator[None]:
    """Hold the write lock from the start, so that what is read inside stays true.

    Every change to the database belongs in one of these. They cannot be nested.
    """
    db.execute("BEGIN IMMEDIATE")
    try:
        yield
    except BaseException:
        db.execute("ROLLBACK")
        raise
    db.execute("COMMIT")


def migrate(db: sqlite3.Connection) -> None:
    """Apply the migrations that are missing. Never edit one that has been released."""
    files = sorted(
        (f for f in resources.files("tinkeeper.migrations").iterdir() if f.name.endswith(".sql")),
        key=lambda f: f.name,
    )
    done: int = db.execute("PRAGMA user_version").fetchone()[0]
    for number, file in enumerate(files, start=1):
        if number > done:
            sql = file.read_text("utf-8")
            try:
                db.executescript(f"BEGIN IMMEDIATE; {sql}; PRAGMA user_version = {number}; COMMIT;")
            except sqlite3.Error:
                if db.in_transaction:
                    db.execute("ROLLBACK")
                raise

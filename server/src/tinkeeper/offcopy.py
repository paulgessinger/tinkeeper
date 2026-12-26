"""The local copy of Open Food Facts: a disposable SQLite file, filled from the product files that
Tinkeeper publishes, see ``api/products.md``.

A program of its own fills it, in ``server/importer``, which needs far less memory and time than
Python would. The server only reads the file, and starts that program when an update is due.

This uses plain ``sqlite3``, because the tables belong to that program: ``copy.rs`` has them.
"""

import json
import logging
import sqlite3
import subprocess
import sys
from collections.abc import Callable, Generator, Iterable, Sequence
from contextlib import closing, contextmanager
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from itertools import batched
from threading import Event, Lock, Thread
from typing import Any

from tinkeeper.barcodes import is_shop_internal
from tinkeeper.clock import now
from tinkeeper.config import Settings

if sys.platform == "win32":
    import msvcrt
else:
    import fcntl

log = logging.getLogger("uvicorn.error")

VERSION = 3
"""Of the tables, as in ``copy.rs``. A copy with others counts as none until it is made again."""


@dataclass(frozen=True)
class Status:
    is_running: bool = False
    count: int = 0
    covered_until: datetime | None = None
    started_at: datetime | None = None
    updated_at: datetime | None = None
    failures: int = 0
    error: str | None = None
    is_full: bool = False
    done: int = 0
    total: int | None = None

    @property
    def percent(self) -> int | None:
        return min(100 * self.done // self.total, 100) if self.total else None


def read_status(settings: Settings) -> Status:
    running = _is_running(settings)
    with _reading(settings) as db:
        row = db.execute("SELECT * FROM state").fetchone() if db else None
        if row is None:
            return Status(running)
        return Status(
            is_running=running,
            count=row["count"],
            covered_until=_time(row["covered_until"]),
            started_at=_time(row["started_at"]),
            updated_at=_time(row["updated_at"]),
            failures=row["failures"],
            error=row["error"],
            is_full=bool(row["is_full"]),
            done=row["done"],
            total=row["total"],
        )
    return Status(running)


def _is_running(settings: Settings) -> bool:
    """The program holds this lock as long as it runs."""
    try:
        with settings.openfoodfacts_path.with_suffix(".lock").open("a") as file:
            if sys.platform == "win32":
                # Only used for development. There are no shared locks here.
                file.seek(0)
                msvcrt.locking(file.fileno(), msvcrt.LK_NBLCK, 1)
            else:
                fcntl.flock(file, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except BlockingIOError, PermissionError:
        return True
    return False


def _time(seconds: int | None) -> datetime | None:
    return None if seconds is None else datetime.fromtimestamp(seconds, UTC)


def find(settings: Settings, codes: Iterable[str]) -> dict[str, dict[str, Any]]:
    """Records in the form of the API, by normalised barcode. Also while an import runs, but not
    during the first one: until its end, the copy has no index and is not complete."""
    found: dict[str, dict[str, Any]] = {}
    with _reading(settings) as db:
        if db and db.execute("SELECT 1 FROM state WHERE covered_until IS NOT NULL").fetchone():
            for some in batched(codes, 500, strict=False):
                marks = ", ".join("?" * len(some))
                for row in db.execute(f"SELECT * FROM products WHERE code IN ({marks})", some):
                    found[row["code"]] = _payload(row)
    return found


def search(
    settings: Settings, words: Sequence[str], limit: int, weighed: bool = False
) -> list[dict[str, Any]]:
    """Products whose brand or name has words that start with these, best first, for the lines of
    receipts. The words are folded like ``receipts.fold`` does, which matches the index.

    Words of one letter are left out: they match too much, and slowly. If no product has all the
    others, the last ones are left out one by one: receipts add sizes and varieties at the end.
    Products without a name are not found. Empty without a complete copy.

    Barcodes of one shop come last, as they cannot be stored, but first for ``weighed`` food, whose
    labels have them. There is one for each weight somebody scanned, so each name comes only once.
    """
    words = [word for word in words if len(word) > 1 and '"' not in word]
    with _reading(settings) as db:
        if (
            not db
            or not db.execute("SELECT 1 FROM state WHERE covered_until IS NOT NULL").fetchone()
        ):
            return []
        for end in range(len(words), 0, -1):
            query = " ".join(f'"{word}"*' for word in words[:end])
            rows = db.execute(
                f"""SELECT code, {_NAME} AS name, brands, quantity FROM (
                    SELECT rowid, rank FROM names WHERE names MATCH ? ORDER BY rank
                    LIMIT {_SEARCHED}
                ) AS found JOIN products ON products.id = found.rowid
                WHERE {_NAME} IS NOT NULL ORDER BY rank""",
                (query,),
            ).fetchall()
            if rows:
                usable = [dict(row) for row in rows if not is_shop_internal(row["code"])]
                of_shops: dict[frozenset[str], dict[str, Any]] = {}
                for row in rows:
                    if is_shop_internal(row["code"]):
                        of_shops.setdefault(_words_of(row), dict(row))
                # Labels of weighed food have 13 digits. Shops print shorter ones on packages.
                loose = [row for row in of_shops.values() if len(row["code"]) == 13]
                others = [row for row in of_shops.values() if len(row["code"]) != 13]
                found = loose + usable + others if weighed else usable + loose + others
                return found[:limit]
    return []


def _words_of(row: sqlite3.Row) -> frozenset[str]:
    """The same for "Chiquita" with "Banane" and for "Banane Chiquita" without a brand."""
    return frozenset(f"{row['brands'] or ''} {row['name']}".casefold().split())


_NAME = "coalesce(products.name, names->>'de', names->>'fr', names->>'en')"
"""The one that is shown, as in ``product_info`` of the rules."""

_SEARCHED = 30
"""Best matches that are looked at, of which those without a name are left out."""


def _payload(row: sqlite3.Row) -> dict[str, Any]:
    names: dict[str, str] = json.loads(row["names"]) if row["names"] else {}
    values = {
        "lang": row["lang"],
        "product_name": row["name"],
        **{f"product_name_{language}": name for language, name in names.items()},
        "brands": row["brands"],
        "quantity": row["quantity"],
        "product_quantity": row["amount"],
        "product_quantity_unit": row["unit"],
        "categories_tags": row["categories"].split(",") if row["categories"] else None,
        "packaging_tags": row["packaging"].split(",") if row["packaging"] else None,
        "packagings": json.loads(row["packagings"]) if row["packagings"] else None,
        "image_front_small_url": _picture(row["code"], row["front"]),
    }
    return {key: value for key, value in values.items() if value is not None}


def _picture(code: str, front: str | None) -> str | None:
    """The address of the small front picture. ``front`` is its language and revision, ``de.7``."""
    if front is None:
        return None
    code = code.zfill(13)
    folder = "/".join([code[:3], code[3:6], code[6:9], code[9:]])
    return f"https://images.openfoodfacts.org/images/products/{folder}/front_{front}.200.jpg"


@contextmanager
def _reading(settings: Settings) -> Generator[sqlite3.Connection | None]:
    """``None`` if there is no copy of this version. If it cannot be read, the block just ends
    early: everything has to work without a copy."""
    path = settings.openfoodfacts_path
    if not settings.openfoodfacts_copy or not path.exists():
        yield None
        return
    try:
        with closing(sqlite3.connect(path, timeout=10)) as db:
            db.row_factory = sqlite3.Row
            yield db if _is_current(db) else None
    except sqlite3.DatabaseError as error:
        log.warning("The copy of Open Food Facts cannot be read: %s", error)


def _is_current(db: sqlite3.Connection) -> bool:
    try:
        (version,) = db.execute("PRAGMA user_version").fetchone()
    except sqlite3.DatabaseError as error:
        log.warning("The copy of Open Food Facts cannot be read: %s", error)
        return False
    return version == VERSION


# Keeping the copy up to date, in the server.

INTERVAL = timedelta(days=1)
FIRST_RETRY = timedelta(minutes=10)


def next_update(status: Status) -> datetime:
    if status.failures and status.started_at:
        return status.started_at + min(FIRST_RETRY * 2 ** min(status.failures - 1, 10), INTERVAL)
    if status.updated_at is None:
        return now()
    return status.updated_at + INTERVAL


class Updater:
    """Starts an update when it is due, or when an administrator asks for one."""

    def __init__(self, settings: Settings, on_updated: Callable[[], None]) -> None:
        self._settings = settings
        self._on_updated = on_updated
        self._wake = Event()
        self._is_requested = False
        self._is_stopping = False
        self._lock = Lock()
        self._process: subprocess.Popen[bytes] | None = None
        self._thread = Thread(target=self._work, name="openfoodfacts-updater")

    def start(self) -> None:
        self._thread.start()

    def request(self) -> None:
        self._is_requested = True
        self._wake.set()

    def stop(self) -> None:
        with self._lock:
            self._is_stopping = True
            if self._process:
                self._process.terminate()
        self._wake.set()
        self._thread.join()

    def _work(self) -> None:
        while not self._is_stopping:
            try:
                due = next_update(read_status(self._settings))
                wait = (due - now()).total_seconds()
                if wait <= 0 or self._is_requested:
                    self._is_requested = False
                    if self._update():
                        self._on_updated()
                    wait = 60  # Then look at the result, but never start again and again
            except Exception:
                log.exception("Updating the copy of Open Food Facts failed")
                wait = 600
            # Not longer than an hour, because the clock can change.
            self._wake.wait(min(max(wait, 1), 3600))
            self._wake.clear()

    def _update(self) -> bool:
        with self._lock:
            if self._is_stopping:
                return False
            self._process = subprocess.Popen(self._settings.openfoodfacts_command)
        result = self._process.wait()
        with self._lock:
            self._process = None
        return result == 0

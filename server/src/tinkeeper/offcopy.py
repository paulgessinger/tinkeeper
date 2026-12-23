"""The local copy of Open Food Facts: a disposable SQLite file, filled from its exports.

Filling it is a process of its own (``offimport.py``), so that its memory is given back at the
end. The server only reads the file, and starts that process when an update is due.
"""

import logging
import subprocess
import sys
from collections.abc import Callable, Generator, Iterable
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from itertools import batched
from threading import Event, Lock, Thread
from typing import Any

from sqlalchemy import Connection, func, select

from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import open_database
from tinkeeper.offimport import UNREADABLE, is_running, products, state

log = logging.getLogger("uvicorn.error")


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
    running = is_running(settings.openfoodfacts_path)
    with _reading(settings) as db:
        row = db.execute(select(state)).one_or_none() if db else None
        if db is None or row is None:
            return Status(running)
        return Status(
            is_running=running,
            count=db.scalar(select(func.max(products.c.id))) or 0,
            covered_until=_time(row.covered_until),
            started_at=_time(row.started_at),
            updated_at=_time(row.updated_at),
            failures=row.failures,
            error=row.error,
            is_full=bool(row.is_full),
            done=row.done,
            total=row.total,
        )
    return Status(running)


def _time(seconds: int | None) -> datetime | None:
    return None if seconds is None else datetime.fromtimestamp(seconds, UTC)


def find(settings: Settings, codes: Iterable[str]) -> dict[str, dict[str, Any]]:
    """Records in the form of the API, by normalised barcode. Also while an import runs."""
    found: dict[str, dict[str, Any]] = {}
    with _reading(settings) as db:
        if db is not None:
            for some in batched(codes, 500, strict=False):
                for row in db.execute(select(products).where(products.c.code.in_(some))):
                    found[row.code] = _payload(row)
    return found


def _payload(row: Any) -> dict[str, Any]:
    values = {
        "product_name": row.name,
        # Comes last when converting, so it does not hide a name that the API gave.
        "product_name_en": row.name_en,
        "brands": row.brands,
        "quantity": row.quantity,
        "product_quantity": row.amount,
        "product_quantity_unit": row.unit,
        "categories_tags": row.categories.split(",") if row.categories else None,
        "packaging_tags": row.packaging.split(",") if row.packaging else None,
        "packagings": row.packagings,
        "image_front_small_url": row.picture,
    }
    return {key: value for key, value in values.items() if value is not None}


@contextmanager
def _reading(settings: Settings) -> Generator[Connection | None]:
    """``None`` if there is no copy. If it cannot be read, the block just ends early:
    everything has to work without a copy."""
    path = settings.openfoodfacts_path
    if not settings.openfoodfacts_copy or not path.exists():
        yield None
        return
    engine = open_database(path)
    try:
        try:
            db = engine.connect()
        except UNREADABLE:
            yield None
            return
        with db:
            yield db
    except UNREADABLE as error:
        log.warning("The copy of Open Food Facts cannot be read: %s", error)
    finally:
        engine.dispose()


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
            self._process = subprocess.Popen(
                [
                    sys.executable,
                    "-m",
                    "tinkeeper.offimport",
                    str(self._settings.openfoodfacts_path.resolve()),
                ]
            )
        result = self._process.wait()
        with self._lock:
            self._process = None
        return result == 0

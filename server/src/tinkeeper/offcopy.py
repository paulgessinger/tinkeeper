"""The local copy of Open Food Facts: a disposable SQLite file, filled from its exports.

Filling it is a process of its own (``tinkeeper update-openfoodfacts``), so that its memory
is given back at the end. The server only reads the file, and starts that process when an
update is due.

What is stored are the original values, so that they can be converted again. Everything is
read as a stream: an export is several gigabytes, and the server has little memory.
"""

import csv
import json
import logging
import math
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import time
import zlib
from collections.abc import Callable, Generator, Iterable, Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from email.utils import parsedate_to_datetime
from itertools import batched
from pathlib import Path
from threading import Event, Lock, Thread
from typing import IO, Any, cast

import httpx2
from sqlalchemy import (
    JSON,
    Column,
    Connection,
    Engine,
    Float,
    Integer,
    MetaData,
    String,
    Table,
    func,
    insert,
    select,
    update,
)
from sqlalchemy.dialects.sqlite import insert as upsert
from sqlalchemy.exc import DatabaseError

from tinkeeper.barcodes import normalise
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import open_database, transaction
from tinkeeper.errors import TinkeeperError
from tinkeeper.openfoodfacts import USER_AGENT

if sys.platform == "win32":
    import msvcrt
else:
    import fcntl

log = logging.getLogger("uvicorn.error")

DATA = "https://static.openfoodfacts.org/data"
EXPORT = f"{DATA}/en.openfoodfacts.org.products.csv.gz"
CHANGES = f"{DATA}/delta"

VERSION = 1
"""Raise it when the tables change. The copy is then made again."""

BATCH = 2000
SPACE_NEEDED = 4 * 1024**3

NUTRITION = {
    "energy_kj": "energy",
    "fat": "fat",
    "saturated_fat": "saturated-fat",
    "carbohydrates": "carbohydrates",
    "sugars": "sugars",
    "fiber": "fiber",
    "proteins": "proteins",
    "salt": "salt",
}
"""Columns, and what Open Food Facts calls them. All per 100 g or 100 ml."""

metadata = MetaData()

# Nothing is ever deleted, so the highest id is the number of products.
products = Table(
    "products",
    metadata,
    Column("id", Integer, primary_key=True),
    Column("code", String, nullable=False, unique=True),
    Column("modified", Integer, nullable=False),
    # In the main language of the package. The export does not have it: its names are
    # English where there is an English one.
    Column("name", String),
    Column("name_en", String),
    Column("brands", String),
    Column("quantity", String),
    Column("amount", Float),
    Column("unit", String),
    # Tags are joined with commas, which they cannot contain.
    Column("categories", String),
    Column("packaging", String),
    # Only the daily changes have these.
    Column("packagings", JSON(none_as_null=True)),
    Column("picture", String),
    # Not used yet.
    Column("ingredients", String),
    Column("allergens", String),
    Column("traces", String),
    Column("additives", String),
    Column("labels", String),
    Column("serving_size", String),
    Column("nutriscore", String),
    Column("nova", Integer),
    *(Column(name, Float) for name in NUTRITION),
)

# One row. Times are seconds since 1970, as in the exports.
state = Table(
    "state",
    metadata,
    Column("id", Integer, primary_key=True),
    # Every change up to here is in the copy. Empty until the first import is complete.
    Column("covered_until", Integer),
    Column("started_at", Integer),
    Column("updated_at", Integer),
    # Unsuccessful attempts since the last successful one, and why the last one failed.
    Column("failures", Integer, nullable=False),
    Column("error", String),
    # Of the current run: bytes of the export, or files with changes.
    Column("is_full", Integer, nullable=False),
    Column("done", Integer, nullable=False),
    Column("total", Integer),
)


UNREADABLE = (DatabaseError, sqlite3.DatabaseError)


class UpdateFailed(Exception):
    """The message is for administrators."""


class AlreadyRunning(Exception):
    pass


# Reading the copy.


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
    is_running = _is_locked(settings)
    with _reading(settings) as db:
        row = db.execute(select(state)).one_or_none() if db else None
        if db is None or row is None:
            return Status(is_running)
        return Status(
            is_running=is_running,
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
    return Status(is_running)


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


# Filling the copy.


def run_update(settings: Settings, http: httpx2.Client | None = None) -> None:
    """Import the export if there is no usable copy, then all changes since."""
    settings.data_dir.mkdir(parents=True, exist_ok=True)
    with _locked(settings):
        engine = _open_for_writing(settings.openfoodfacts_path)
        try:
            with engine.connect() as db:
                _run(db, settings, http or _http_client())
        finally:
            engine.dispose()


def _run(db: Connection, settings: Settings, http: httpx2.Client) -> None:
    before = db.execute(select(state)).one()
    # Counted as a failure until it has worked, in case the process is killed.
    _set_state(
        db,
        started_at=_seconds(now()),
        failures=before.failures + 1,
        error="The last update was interrupted.",
        done=0,
        total=None,
    )
    try:
        changes = _list_changes(http)
        covered = before.covered_until
        needed = _changes_since(covered, changes)
        _set_state(db, is_full=needed is None)
        if needed is None:
            free = shutil.disk_usage(settings.data_dir).free
            if free < SPACE_NEEDED and covered is None:
                raise UpdateFailed(
                    f"There is not enough space: {free / 1024**3:.1f} GB are free, "
                    f"{SPACE_NEEDED // 1024**3} GB are needed."
                )
            covered = _import_export(db, http)
            _set_state(db, covered_until=covered)
            needed = _changes_since(covered, changes) or []
        _set_state(db, is_full=False, done=0, total=len(needed))
        for number, file in enumerate(needed, 1):
            _import_changes(db, http, file)
            _set_state(db, covered_until=file.end, done=number)
    except (UpdateFailed, OSError) as error:
        db.rollback()
        _set_state(db, error=str(error))
        raise
    except KeyboardInterrupt:
        # Stopped on purpose, so it can start again at once.
        db.rollback()
        _set_state(db, failures=before.failures, error=before.error, started_at=before.started_at)
        raise
    _set_state(db, failures=0, error=None, updated_at=_seconds(now()))


def _seconds(time: datetime) -> int:
    return int(time.timestamp())


def _set_state(db: Connection, **values: object) -> None:
    with transaction(db):
        db.execute(update(state).values(values))


def _open_for_writing(path: Path) -> Engine:
    engine = open_database(path)
    try:
        if _is_usable(engine):
            return engine
    except UNREADABLE:
        pass
    engine.dispose()
    for suffix in ("", "-wal", "-shm"):
        path.with_name(path.name + suffix).unlink(missing_ok=True)
    engine = open_database(path)
    with engine.connect() as db, transaction(db):
        metadata.create_all(db)
        db.execute(insert(state).values(id=1, failures=0, is_full=1, done=0))
        db.exec_driver_sql(f"PRAGMA user_version = {VERSION}")
    return engine


def _is_usable(engine: Engine) -> bool:
    with engine.connect() as db:
        return (
            db.exec_driver_sql("PRAGMA user_version").scalar() == VERSION
            and db.execute(select(state)).first() is not None
        )


# One process at a time.


@contextmanager
def _locked(settings: Settings) -> Generator[None]:
    with _lock_file(settings).open("a") as file:
        for attempt in range(10):
            try:
                _lock(file)
                break
            except BlockingIOError:
                # The settings page also takes the lock for a moment, to see if it is free.
                if attempt == 9:
                    raise AlreadyRunning from None
                time.sleep(0.1)
        yield


def _is_locked(settings: Settings) -> bool:
    try:
        with _lock_file(settings).open("a") as file:
            _lock(file, shared=True)
    except BlockingIOError:
        return True
    return False


def _lock(file: IO[str], *, shared: bool = False) -> None:
    """Until the file is closed. Raises ``BlockingIOError`` if another process has it."""
    if sys.platform == "win32":
        # Only used for development. There are no shared locks here.
        file.seek(0)
        try:
            msvcrt.locking(file.fileno(), msvcrt.LK_NBLCK, 1)
        except PermissionError as error:
            raise BlockingIOError from error
    else:
        fcntl.flock(file, (fcntl.LOCK_SH if shared else fcntl.LOCK_EX) | fcntl.LOCK_NB)


def _lock_file(settings: Settings) -> Path:
    return settings.data_dir / "openfoodfacts.lock"


# The daily changes. Open Food Facts keeps the files for about two weeks.


@dataclass(frozen=True)
class Changes:
    name: str
    start: int
    end: int


def _list_changes(http: httpx2.Client) -> list[Changes]:
    try:
        response = http.get(f"{CHANGES}/index.txt")
        response.raise_for_status()
    except httpx2.HTTPError as error:
        raise UpdateFailed(f"Open Food Facts cannot be reached ({_reason(error)}).") from error
    names = re.findall(
        r"^(openfoodfacts_products_([0-9]{1,12})_([0-9]{1,12})\.json\.gz)\s*$",
        response.text,
        re.MULTILINE,
    )
    if not names:
        raise UpdateFailed("Open Food Facts does not list any changes.")
    changes = [Changes(name, int(start), int(end)) for name, start, end in names]
    return sorted(changes, key=lambda file: file.start)


def _changes_since(covered: int | None, changes: list[Changes]) -> list[Changes] | None:
    """In order. ``None`` if some are missing, so that the export is needed."""
    if covered is None:
        return None
    needed: list[Changes] = []
    until = covered
    for file in changes:
        if file.end <= until:
            continue
        if file.start > until:
            return None
        needed.append(file)
        until = file.end
    return needed


def _import_changes(db: Connection, http: httpx2.Client, file: Changes) -> None:
    lines = _lines(_Download(http, f"{CHANGES}/{file.name}"))
    rows = (row for line in lines if (row := _from_json(line)))
    for some in batched(rows, BATCH, strict=False):
        with transaction(db):
            _store(db, some)


def _import_export(db: Connection, http: httpx2.Client) -> int:
    """Return up to when it surely has all changes."""
    download = _Download(http, EXPORT)
    lines = _lines(download)
    header = next(lines, b"").decode("utf-8", "replace").split("\t")
    if missing := {"code", "last_modified_t", "product_name"} - set(header):
        raise UpdateFailed(f"The export has no column {min(missing)}.")
    rows = (row for line in lines if (row := _from_csv(header, line)))
    for some in batched(rows, BATCH, strict=False):
        with transaction(db):
            _store(db, some)
            db.execute(update(state).values(done=download.position, total=download.total))
    if download.changed_at is None:
        raise UpdateFailed("The export does not say how old it is.")
    # That is when it was finished. Writing it takes hours, so go back a day.
    return _seconds(download.changed_at - timedelta(days=1))


def _store(db: Connection, rows: Iterable[dict[str, Any]]) -> None:
    statement = upsert(products)
    new = statement.excluded
    changed = {c.name: new[c.name] for c in products.c if c.name not in ("id", "code")}
    db.execute(
        statement.on_conflict_do_update(
            index_elements=[products.c.code],
            # What the export does not have stays as the changes said.
            set_=changed
            | {name: func.coalesce(new[name], products.c[name]) for name in ("name", "packagings")},
            # The export can be older than the changes that are already here.
            where=new.modified >= products.c.modified,
        ),
        list(rows),
    )


# Converting records. As in openfoodfacts.py, any field can hold anything.


def _from_csv(header: list[str], line: bytes) -> dict[str, Any] | None:
    text = line.decode("utf-8", "replace")
    # Values never contain line breaks, so a wrong quotation mark only spoils one line.
    values = next(csv.reader([text], delimiter="\t")) if '"' in text else text.split("\t")
    if len(values) != len(header):
        return None
    record = dict(zip(header, values, strict=True))
    get = record.get
    return _row(
        code=get("code"),
        modified=get("last_modified_t"),
        name=None,
        name_en=get("product_name"),
        brands=get("brands"),
        quantity=get("quantity"),
        amount=get("product_quantity"),
        unit=None,
        categories=get("categories_tags"),
        packaging=get("packaging_tags"),
        packagings=None,
        picture=get("image_small_url"),
        ingredients=get("ingredients_text"),
        allergens=get("allergens"),
        traces=get("traces_tags"),
        additives=get("additives_tags"),
        labels=get("labels_tags"),
        serving_size=get("serving_size"),
        nutriscore=get("nutriscore_grade"),
        nova=get("nova_group"),
        nutrition={name: get(f"{key}_100g") for name, key in NUTRITION.items()},
    )


def _from_json(line: bytes) -> dict[str, Any] | None:
    try:
        record = json.loads(line)
    except ValueError, RecursionError:
        return None
    if not isinstance(record, dict):
        return None
    get = cast(dict[str, Any], record).get
    if get("product_type") not in (None, "food"):
        return None
    lang = get("lang")
    return _row(
        code=get("code"),
        modified=get("last_modified_t"),
        name=get("product_name") or get(f"product_name_{lang}"),
        name_en=get("product_name_en"),
        brands=get("brands"),
        quantity=get("quantity"),
        amount=get("product_quantity"),
        unit=get("product_quantity_unit"),
        categories=_joined(get("categories_tags")),
        packaging=_joined(get("packaging_tags")),
        packagings=_packagings(get("packagings")),
        picture=_picture(get("code"), get("images"), lang),
        ingredients=get("ingredients_text"),
        allergens=_joined(get("allergens_tags")),
        traces=_joined(get("traces_tags")),
        additives=_joined(get("additives_tags")),
        labels=_joined(get("labels_tags")),
        serving_size=get("serving_size"),
        nutriscore=get("nutriscore_grade"),
        nova=get("nova_group"),
        nutrition=_nutrition(get("nutrition")),
    )


def _row(
    *,
    code: object,
    modified: object,
    amount: object,
    unit: object,
    packagings: object,
    nova: object,
    nutrition: dict[str, object],
    **texts: object,
) -> dict[str, Any] | None:
    try:
        code = normalise(code if isinstance(code, str) else "")
    except TinkeeperError:
        return None  # Nothing that can be scanned
    row: dict[str, Any] = {name: _text(value) for name, value in texts.items()}
    return row | {
        "code": code,
        "modified": int(_number(modified) or 0),
        "amount": _number(amount),
        "unit": _text(unit) or _unit(row["quantity"]),
        "packagings": packagings,
        "nova": int(_number(nova) or 0) or None,
        **{name: _number(nutrition.get(name)) for name in NUTRITION},
    }


def _text(value: object) -> str | None:
    if not isinstance(value, str):
        return None
    # JSON can hold halves of characters, which cannot be stored.
    return value.strip().encode("utf-8", "replace").decode("utf-8") or None


def _number(value: object) -> float | None:
    if not isinstance(value, int | float | str) or isinstance(value, bool):
        return None
    try:
        number = float(value)
    except ValueError, OverflowError:
        return None
    return number if math.isfinite(number) and abs(number) < 1e15 else None


def _joined(tags: object) -> str | None:
    if not isinstance(tags, list):
        return None
    texts = [tag for tag in cast(list[object], tags) if isinstance(tag, str) and "," not in tag]
    return ",".join(texts) or None


_WEIGHTS = frozenset(["g", "gr", "gram", "grams", "gramm", "gramme", "grammes", "kg", "oz", "lb"])
_VOLUMES = frozenset(["ml", "cl", "dl", "l", "liter", "litre", "litres"])


def _unit(quantity: str | None) -> str | None:
    """The export has the amount in g or ml, but does not say in which of them."""
    text = (quantity or "").casefold().replace("fl oz", "ml").replace("fl. oz", "ml")
    words = set(re.findall(r"[a-z]+", text))
    is_weight, is_volume = bool(words & _WEIGHTS), bool(words & _VOLUMES)
    if is_weight == is_volume:
        return None
    return "g" if is_weight else "ml"


def _packagings(value: object) -> list[dict[str, str]] | None:
    """Only what the shape is guessed from."""
    result: list[dict[str, str]] = []
    for part in cast(list[object], value) if isinstance(value, list) else []:
        if isinstance(part, dict):
            values = cast(dict[str, object], part)
            texts = {key: _text(values.get(key)) for key in ("shape", "material")}
            if texts["shape"]:
                result.append({key: text for key, text in texts.items() if text})
    return result or None


def _picture(code: object, images: object, lang: object) -> str | None:
    """The address of the small front picture, which the changes do not contain."""
    try:
        fronts = cast(Any, images)["selected"]["front"]
        language = lang if lang in fronts else min(fronts)
        revision = int(fronts[language]["rev"])
    except KeyError, TypeError, ValueError:
        return None
    if not isinstance(code, str) or not re.fullmatch(r"[a-z]{2,3}", str(language)):
        return None
    padded = code.zfill(13)
    folder = "/".join((padded[:3], padded[3:6], padded[6:9], padded[9:]))
    name = f"front_{language}.{revision}.200.jpg"
    return f"https://images.openfoodfacts.org/images/products/{folder}/{name}"


def _nutrition(value: object) -> dict[str, object]:
    try:
        found = cast(Any, value)["aggregated_set"]
        if found["per"] not in ("100g", "100ml"):
            return {}
        nutrients = cast(dict[str, dict[str, object]], found["nutrients"])
        return {name: nutrients.get(key, {}).get("value") for name, key in NUTRITION.items()}
    except KeyError, TypeError, AttributeError:
        return {}


# Downloading.

ATTEMPTS = 8
CHUNK = 64 * 1024
LONGEST_LINE = 64 * 1024 * 1024


def _http_client() -> httpx2.Client:
    return httpx2.Client(
        timeout=httpx2.Timeout(60, connect=10),
        headers={"User-Agent": USER_AGENT, "Accept-Encoding": "identity"},
        follow_redirects=True,
    )


class _Download:
    """A file as it arrives. If the connection breaks, it goes on where it stopped."""

    def __init__(self, http: httpx2.Client, url: str) -> None:
        self._http = http
        self._url = url
        self._etag: str | None = None
        self.position = 0
        self.total: int | None = None
        self.changed_at: datetime | None = None

    def __iter__(self) -> Iterator[bytes]:
        failures = 0
        while True:
            try:
                for chunk in self._part():
                    failures = 0
                    yield chunk
                return
            except httpx2.HTTPError as error:
                status = _status_code(error)
                failures += 1
                is_final = status is not None and status < 500 and status != 429
                if is_final or failures == ATTEMPTS:
                    raise UpdateFailed(f"The download failed ({_reason(error)}).") from error
                time.sleep(min(2.0**failures, 60))

    def _part(self) -> Iterator[bytes]:
        headers = {"Range": f"bytes={self.position}-"} if self.position else {}
        if self.position and self._etag:
            headers["If-Range"] = self._etag
        with self._http.stream("GET", self._url, headers=headers) as response:
            response.raise_for_status()
            if self.position == 0:
                self._etag = response.headers.get("ETag")
                self.changed_at = _http_date(response.headers.get("Last-Modified"))
                length = response.headers.get("Content-Length", "")
                self.total = int(length) if length.isdecimal() else None
            elif response.status_code != 206 or response.headers.get("ETag") != self._etag:
                raise UpdateFailed("The file was replaced during the download.")
            for chunk in response.iter_raw(CHUNK):
                self.position += len(chunk)
                yield chunk


def _http_date(value: str | None) -> datetime | None:
    try:
        return parsedate_to_datetime(value) if value else None
    except ValueError:
        return None


def _status_code(error: httpx2.HTTPError) -> int | None:
    return error.response.status_code if isinstance(error, httpx2.HTTPStatusError) else None


def _reason(error: httpx2.HTTPError) -> str:
    status = _status_code(error)
    return f"error {status}" if status else type(error).__name__


def _lines(compressed: Iterable[bytes]) -> Iterator[bytes]:
    rest = b""
    for data in _decompressed(compressed):
        first, *more = data.split(b"\n")
        rest += first
        if more:
            yield rest
            yield from more[:-1]
            rest = more[-1]
        if len(rest) > LONGEST_LINE:
            raise UpdateFailed("The file is damaged: a line does not end.")
    if rest:
        yield rest


def _decompressed(compressed: Iterable[bytes]) -> Iterator[bytes]:
    """In pieces of limited size, however well it is compressed."""
    unzip = zlib.decompressobj(wbits=31)
    try:
        for chunk in compressed:
            while chunk:
                if unzip.eof:
                    unzip = zlib.decompressobj(wbits=31)  # Several files, one after another
                if data := unzip.decompress(chunk, 1024 * 1024):
                    yield data
                chunk = unzip.unused_data if unzip.eof else unzip.unconsumed_tail
    except zlib.error as error:
        raise UpdateFailed("The file is damaged.") from error
    if not unzip.eof:
        raise UpdateFailed("The file is incomplete.")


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
                [sys.executable, "-m", "tinkeeper", "update-openfoodfacts"],
                env=os.environ | {"TINKEEPER_DATA_DIR": str(self._settings.data_dir.resolve())},
            )
        result = self._process.wait()
        with self._lock:
            self._process = None
        return result == 0

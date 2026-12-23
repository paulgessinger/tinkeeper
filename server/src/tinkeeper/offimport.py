"""Filling the local copy of Open Food Facts from its exports.

This runs as a process of its own (``python -m tinkeeper.offimport``), beside the server and
in the same little memory. Import only what it needs here: the modules it loads take more
memory than its work. `test_the_import_loads_little` checks that.

What is stored are the original values, so that they can be converted again. Everything is
read as a stream: an export is several gigabytes.
"""

import csv
import json
import math
import re
import shutil
import signal
import sqlite3
import sys
import time
import zlib
from collections.abc import Generator, Iterable, Iterator
from contextlib import closing, contextmanager
from dataclasses import dataclass
from datetime import datetime, timedelta
from email.utils import parsedate_to_datetime
from itertools import batched
from pathlib import Path
from typing import IO, Any, cast

import httpx2

from tinkeeper import USER_AGENT
from tinkeeper.barcodes import normalise
from tinkeeper.clock import now
from tinkeeper.errors import TinkeeperError

if sys.platform == "win32":
    import msvcrt
else:
    import fcntl

DATA = "https://static.openfoodfacts.org/data"
EXPORT = f"{DATA}/en.openfoodfacts.org.products.csv.gz"
CHANGES = f"{DATA}/delta"

VERSION = 1
"""Raise it when the tables change. The copy is then made again."""

BATCH = 500
"""Rows in memory at once. 2000 need 7 MB more and are hardly faster, 100 save only 2 MB."""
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

# Plain sqlite3 instead of SQLAlchemy, only for this file: with SQLAlchemy, this process needs
# 63 MB instead of 44. The server reads the file in the same way, so that the layout is only
# defined here.

PRODUCTS = {
    "code": "VARCHAR NOT NULL UNIQUE",
    "modified": "INTEGER NOT NULL",
    # In the main language of the package. The export does not have it: its names are
    # English where there is an English one.
    "name": "VARCHAR",
    "name_en": "VARCHAR",
    "brands": "VARCHAR",
    "quantity": "VARCHAR",
    "amount": "FLOAT",
    "unit": "VARCHAR",
    # Tags are joined with commas, which they cannot contain.
    "categories": "VARCHAR",
    "packaging": "VARCHAR",
    # Only the daily changes have these.
    "packagings": "JSON",
    "picture": "VARCHAR",
    # Not used yet.
    "ingredients": "VARCHAR",
    "allergens": "VARCHAR",
    "traces": "VARCHAR",
    "additives": "VARCHAR",
    "labels": "VARCHAR",
    "serving_size": "VARCHAR",
    "nutriscore": "VARCHAR",
    "nova": "INTEGER",
    **dict.fromkeys(NUTRITION, "FLOAT"),
}
"""The columns, besides the id. Nothing is ever deleted, so the highest id is the number of
products."""

# One row. Times are seconds since 1970, as in the exports.
STATE = {
    # Every change up to here is in the copy. Empty until the first import is complete.
    "covered_until": "INTEGER",
    "started_at": "INTEGER",
    "updated_at": "INTEGER",
    # Unsuccessful attempts since the last successful one, and why the last one failed.
    "failures": "INTEGER NOT NULL",
    "error": "VARCHAR",
    # Of the current run: bytes of the export, or files with changes.
    "is_full": "INTEGER NOT NULL",
    "done": "INTEGER NOT NULL",
    "total": "INTEGER",
}


class UpdateFailed(Exception):
    """The message is for administrators."""


class AlreadyRunning(Exception):
    pass


def main(path: Path) -> int:
    """For the command line. Return the exit code."""
    # The server ends it this way when it stops.
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    try:
        count = run_update(path)
    except AlreadyRunning:
        print("An update is running already", file=sys.stderr)
    except (UpdateFailed, OSError) as error:
        print(f"Open Food Facts: {error}", file=sys.stderr)
    except KeyboardInterrupt:
        print("Open Food Facts: stopped", file=sys.stderr)
    else:
        print(f"Open Food Facts: {count} products")
        return 0
    return 1


def run_update(path: Path, http: httpx2.Client | None = None) -> int:
    """Import the export if there is no usable copy, then all changes since.

    Return the number of products."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with _locked(path), closing(_open_for_writing(path)) as db:
        _run(db, path, http or _http_client())
        return db.execute("SELECT max(id) FROM products").fetchone()[0] or 0


def _run(db: sqlite3.Connection, path: Path, http: httpx2.Client) -> None:
    before = db.execute("SELECT * FROM state").fetchone()
    # Counted as a failure until it has worked, in case the process is killed.
    _set_state(
        db,
        started_at=_seconds(now()),
        failures=before["failures"] + 1,
        error="The last update was interrupted.",
        done=0,
        total=None,
    )
    try:
        changes = _list_changes(http)
        covered = before["covered_until"]
        needed = _changes_since(covered, changes)
        _set_state(db, is_full=needed is None)
        if needed is None:
            free = shutil.disk_usage(path.parent).free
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
        _set_state(
            db, failures=before["failures"], error=before["error"], started_at=before["started_at"]
        )
        raise
    _set_state(db, failures=0, error=None, updated_at=_seconds(now()))


def _seconds(time: datetime) -> int:
    return int(time.timestamp())


def _set_state(db: sqlite3.Connection, **values: object) -> None:
    with _transaction(db):
        _write_state(db, **values)


def _write_state(db: sqlite3.Connection, **values: object) -> None:
    db.execute(f"UPDATE state SET {', '.join(f'{name} = :{name}' for name in values)}", values)


def open_copy(path: Path) -> sqlite3.Connection:
    # Python must not start transactions by itself.
    db = sqlite3.connect(path, timeout=10, isolation_level=None)
    db.row_factory = sqlite3.Row
    return db


@contextmanager
def _transaction(db: sqlite3.Connection) -> Generator[None]:
    db.execute("BEGIN IMMEDIATE")
    try:
        yield
        db.execute("COMMIT")
    except BaseException:
        db.rollback()
        raise


def _open_for_writing(path: Path) -> sqlite3.Connection:
    db = open_copy(path)
    try:
        if _is_usable(db):
            return db
    except sqlite3.DatabaseError:
        pass
    db.close()
    for suffix in ("", "-wal", "-shm"):
        path.with_name(path.name + suffix).unlink(missing_ok=True)
    db = open_copy(path)
    _prepare(db)
    with _transaction(db):
        for table, columns in (("products", PRODUCTS), ("state", STATE)):
            described = ", ".join(f"{name} {kind}" for name, kind in columns.items())
            db.execute(f"CREATE TABLE {table} (id INTEGER NOT NULL PRIMARY KEY, {described})")
        db.execute("INSERT INTO state (id, failures, is_full, done) VALUES (1, 0, 1, 0)")
        db.execute(f"PRAGMA user_version = {VERSION}")
    return db


def _is_usable(db: sqlite3.Connection) -> bool:
    _prepare(db)
    (version,) = db.execute("PRAGMA user_version").fetchone()
    return version == VERSION and db.execute("SELECT * FROM state").fetchone() is not None


def _prepare(db: sqlite3.Connection) -> None:
    db.execute("PRAGMA journal_mode = WAL")
    db.execute("PRAGMA synchronous = FULL")
    db.execute("PRAGMA secure_delete = ON")


# One process at a time.


@contextmanager
def _locked(path: Path) -> Generator[None]:
    with _lock_file(path).open("a") as file:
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


def is_running(path: Path) -> bool:
    try:
        with _lock_file(path).open("a") as file:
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


def _lock_file(path: Path) -> Path:
    return path.with_suffix(".lock")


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


def _import_changes(db: sqlite3.Connection, http: httpx2.Client, file: Changes) -> None:
    lines = _lines(_Download(http, f"{CHANGES}/{file.name}"))
    rows = (row for line in lines if (row := _from_json(line)))
    for some in batched(rows, BATCH, strict=False):
        with _transaction(db):
            _store(db, some)


def _import_export(db: sqlite3.Connection, http: httpx2.Client) -> int:
    """Return up to when it surely has all changes."""
    download = _Download(http, EXPORT)
    lines = _lines(download)
    header = next(lines, b"").decode("utf-8", "replace").split("\t")
    if missing := {"code", "last_modified_t", "product_name"} - set(header):
        raise UpdateFailed(f"The export has no column {min(missing)}.")
    rows = (row for line in lines if (row := _from_csv(header, line)))
    for some in batched(rows, BATCH, strict=False):
        with _transaction(db):
            _store(db, some)
            _write_state(db, done=download.position, total=download.total)
    if download.changed_at is None:
        raise UpdateFailed("The export does not say how old it is.")
    # That is when it was finished. Writing it takes hours, so go back a day.
    return _seconds(download.changed_at - timedelta(days=1))


def _upsert() -> str:
    changes = {name: f"excluded.{name}" for name in PRODUCTS if name != "code"}
    # What the export does not have stays as the changes said.
    for name in ("name", "packagings"):
        changes[name] = f"coalesce(excluded.{name}, products.{name})"
    return (
        f"INSERT INTO products ({', '.join(PRODUCTS)}) "
        f"VALUES ({', '.join(f':{name}' for name in PRODUCTS)}) "
        f"ON CONFLICT (code) DO UPDATE "
        f"SET {', '.join(f'{name} = {value}' for name, value in changes.items())} "
        # The export can be older than the changes that are already here.
        "WHERE excluded.modified >= products.modified"
    )


UPSERT = _upsert()


def _store(db: sqlite3.Connection, rows: Iterable[dict[str, Any]]) -> None:
    db.executemany(UPSERT, rows)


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


def _packagings(value: object) -> str | None:
    """Only what the shape is guessed from, as JSON."""
    result: list[dict[str, str]] = []
    for part in cast(list[object], value) if isinstance(value, list) else []:
        if isinstance(part, dict):
            values = cast(dict[str, object], part)
            texts = {key: _text(values.get(key)) for key in ("shape", "material")}
            if texts["shape"]:
                result.append({key: text for key, text in texts.items() if text})
    return json.dumps(result) if result else None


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


if __name__ == "__main__":
    sys.exit(main(Path(sys.argv[1])))

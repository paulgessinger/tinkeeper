"""The local copy of Open Food Facts, filled from made-up exports."""

import gzip
import json
import os
import sqlite3
import subprocess
import sys
from collections.abc import Callable, Generator
from contextlib import closing
from datetime import UTC, datetime, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from subprocess import PIPE
from threading import Event, Thread
from typing import Any

import httpx2
import pytest
from conftest import CONTACT
from fastapi.testclient import TestClient
from sqlalchemy import Connection, insert, select
from typer.testing import CliRunner

from tinkeeper import cli, offcopy, openfoodfacts, receipts
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import transaction
from tinkeeper.demo import HOUSEHOLD_ID
from tinkeeper.models import LookupStatus, PackageShape, Size, SizeUnit
from tinkeeper.offcopy import Status, find, next_update, read_status
from tinkeeper.products import look_up, refresh_records
from tinkeeper.schema import source_records

NUTELLA = "3017620422003"
SPAGHETTI = "8076800195057"
UNKNOWN = "4000000002741"

NAME = "tinkeeper-offimport.exe" if sys.platform == "win32" else "tinkeeper-offimport"
IMPORTER = Path(__file__).parents[1] / "importer" / "target" / "debug" / NAME

DAY = 86400
EXPORTED = datetime(2026, 12, 22, 10, tzinfo=UTC)
START = int(EXPORTED.timestamp()) - 4 * DAY
HEADER = [
    "code",
    "last_modified_t",
    "product_name",
    "brands",
    "quantity",
    "product_quantity",
    "categories_tags",
    "packaging_tags",
    "image_small_url",
    "fat_100g",
]


def line(code: str, name: str, modified: int = 1000, **values: str) -> str:
    record = {"code": code, "last_modified_t": str(modified), "product_name": name} | values
    return "\t".join(record.get(column, "") for column in HEADER)


class UpdateFailed(Exception):
    pass


class Upstream:
    """The files of Open Food Facts. The changes are one file per day, from ``START``."""

    def __init__(self) -> None:
        self.export = [line(NUTELLA, "Nutella", quantity="400 g", product_quantity="400")]
        self.changes: list[list[dict[str, Any]]] = [[], [], [], []]
        self.first = 0
        self.break_at: list[int] = []
        self.etag = '"1"'
        self.status = 200
        self.requests: list[str] = []
        self.senders: set[str | None] = set()
        self.ranges: list[str | None] = []
        self.on_request: Callable[[], None] = lambda: None
        self.address = ""

    def start_update(self, settings: Settings, *options: str) -> subprocess.Popen[str]:
        path = settings.openfoodfacts_path
        options = ("--source", self.address, "--first-delay", "0", "--space-needed", "0", *options)
        return subprocess.Popen([IMPORTER, path, *options], stdout=PIPE, stderr=PIPE, text=True)

    def update(self, settings: Settings, *options: str) -> str:
        with self.start_update(settings, *options) as process:
            output, errors = process.communicate(timeout=20)
        if process.returncode:
            raise UpdateFailed(errors)
        return output

    def name(self, day: int) -> str:
        start = START + day * DAY
        return f"openfoodfacts_products_{start}_{start + DAY}.json.gz"

    def answer(self, request: BaseHTTPRequestHandler) -> None:
        self.on_request()
        name = request.path.rpartition("/")[2]
        self.requests.append(name)
        self.senders.add(request.headers.get("User-Agent"))
        days = range(self.first, len(self.changes))
        if self.status != 200:
            return self.send(request, b"", self.status)
        if name == "index.txt":
            return self.send(request, "".join(f"{self.name(d)}\n" for d in reversed(days)).encode())
        for day in days:
            if name == self.name(day):
                text = "\n".join(json.dumps(record) for record in self.changes[day])
                return self.send(request, gzip.compress(text.encode()))
        content = gzip.compress("\n".join(["\t".join(HEADER), *self.export, ""]).encode(), mtime=0)
        self.ranges.append(request.headers.get("Range"))
        start = int(request.headers.get("Range", "bytes=0-")[6:-1])
        end = self.break_at.pop(0) if self.break_at else None
        self.send(
            request,
            content[start:],
            206 if start else 200,
            None if end is None else max(end - start, 0),
        )

    def send(
        self,
        request: BaseHTTPRequestHandler,
        body: bytes,
        status: int = 200,
        end: int | None = None,
    ) -> None:
        request.send_response(status)
        request.send_header("ETag", self.etag)
        request.send_header("Last-Modified", EXPORTED.strftime("%a, %d %b %Y %H:%M:%S GMT"))
        request.send_header("Content-Length", str(len(body)))
        request.end_headers()
        # If it is less than that, the connection breaks.
        request.wfile.write(body[:end])


@pytest.fixture
def upstream() -> Generator[Upstream]:
    if not IMPORTER.exists():
        pytest.fail("The program that is tested here is missing: run `just importer`")
    upstream = Upstream()

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            upstream.answer(self)

        def log_message(self, format: str, *args: object) -> None:
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        upstream.address = f"http://127.0.0.1:{server.server_port}"
        thread = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01})
        thread.start()
        yield upstream
        server.shutdown()
        thread.join()


@pytest.fixture
def settings(tmp_path: Path) -> Settings:
    return Settings(
        data_dir=tmp_path,
        dev_login=True,
        openfoodfacts_copy=True,
        openfoodfacts_importer=str(IMPORTER),
    )


def names(settings: Settings, *codes: str) -> list[str | None]:
    found = find(settings, codes)
    return [
        openfoodfacts.to_product_info(code, found[code]).name if code in found else None
        for code in codes
    ]


# Importing


def test_no_copy(settings: Settings) -> None:
    assert find(settings, [NUTELLA]) == {}
    assert read_status(settings) == Status()


def test_first_import(settings: Settings, upstream: Upstream) -> None:
    upstream.changes[3] = [
        {"code": SPAGHETTI, "last_modified_t": 5, "product_name": "Spaghetti"},
        {"code": UNKNOWN, "last_modified_t": 5, "product_name": "Soap", "product_type": "beauty"},
    ]
    upstream.update(settings)
    assert names(settings, NUTELLA, SPAGHETTI, UNKNOWN) == ["Nutella", "Spaghetti", None]
    # The export is taken to be a day older than it says.
    assert upstream.requests[1:] == [
        "en.openfoodfacts.org.products.csv.gz",
        upstream.name(3),
    ]
    status = read_status(settings)
    assert (status.count, status.failures, status.error) == (2, 0, None)
    assert status.covered_until == EXPORTED
    assert not status.is_running


@pytest.mark.parametrize(
    ("contact", "sender"),
    [
        (CONTACT, "Tinkeeper/0.1 (cook@example.com)"),
        ("", "Tinkeeper/0.1"),
        (None, "Tinkeeper/0.1"),
    ],
)
def test_contact_address(
    settings: Settings,
    upstream: Upstream,
    monkeypatch: pytest.MonkeyPatch,
    contact: str | None,
    sender: str,
) -> None:
    """The copy does not need one, but Open Food Facts is told if there is one."""
    if contact is None:
        monkeypatch.delenv("TINKEEPER_OPENFOODFACTS_CONTACT")
    else:
        monkeypatch.setenv("TINKEEPER_OPENFOODFACTS_CONTACT", contact)
    upstream.update(settings)
    assert names(settings, NUTELLA) == ["Nutella"]
    assert upstream.senders == {sender}
    # Others could see it there.
    assert CONTACT not in " ".join(settings.openfoodfacts_command)


def test_only_new_changes(settings: Settings, upstream: Upstream) -> None:
    upstream.update(settings)
    upstream.requests.clear()
    upstream.update(settings)
    assert upstream.requests == ["index.txt"]

    upstream.changes.append([{"code": NUTELLA, "last_modified_t": 2000, "product_name": "New"}])
    upstream.update(settings)
    assert upstream.requests[1:] == ["index.txt", upstream.name(4)]
    assert names(settings, NUTELLA) == ["New"]


def test_missed_changes_need_the_export(settings: Settings, upstream: Upstream) -> None:
    upstream.update(settings)
    upstream.changes += [[], [], []]
    upstream.first = 5
    upstream.requests.clear()
    # The export is still the old one, so the changes after it cannot be applied either.
    upstream.update(settings)
    assert upstream.requests[1] == "en.openfoodfacts.org.products.csv.gz"
    assert names(settings, NUTELLA) == ["Nutella"]


def test_older_record_does_not_replace_newer(settings: Settings, upstream: Upstream) -> None:
    upstream.changes[3] = [
        {"code": NUTELLA, "last_modified_t": 2000, "product_name": "New"},
        {"code": NUTELLA, "last_modified_t": 1999, "product_name": "Old"},
    ]
    upstream.update(settings)
    assert names(settings, NUTELLA) == ["New"]


def test_name_in_the_language_of_the_package(settings: Settings, upstream: Upstream) -> None:
    """The export only has the English one."""
    upstream.update(settings)
    german = {"product_name": "Nuss-Nougat-Creme", "product_name_en": "Hazelnut spread"}
    upstream.changes.append([{"code": NUTELLA, "last_modified_t": 1000, **german}])
    upstream.update(settings)
    assert names(settings, NUTELLA) == ["Nuss-Nougat-Creme"]


def test_connection_breaks(settings: Settings, upstream: Upstream) -> None:
    upstream.export += [line(SPAGHETTI, "Spaghetti")]
    upstream.break_at = [20, 5, 30]
    upstream.update(settings)
    assert names(settings, NUTELLA, SPAGHETTI) == ["Nutella", "Spaghetti"]
    assert upstream.ranges == [None, "bytes=20-", "bytes=20-", "bytes=30-"]


def test_file_replaced_during_download(settings: Settings, upstream: Upstream) -> None:
    upstream.break_at = [20]

    def replace() -> None:
        if upstream.ranges:
            upstream.etag = '"2"'

    upstream.on_request = replace
    with pytest.raises(UpdateFailed, match="replaced"):
        upstream.update(settings)
    status = read_status(settings)
    assert (status.failures, status.covered_until) == (1, None)
    assert "replaced" in (status.error or "")
    upstream.update(settings)
    assert read_status(settings).failures == 0


def test_upstream_down(settings: Settings, upstream: Upstream) -> None:
    upstream.status = 503
    for _ in range(2):
        with pytest.raises(UpdateFailed, match="503"):
            upstream.update(settings)
    status = read_status(settings)
    assert status.failures == 2
    assert "503" in (status.error or "")


def test_not_enough_space(settings: Settings, upstream: Upstream) -> None:
    with pytest.raises(UpdateFailed, match="not enough space"):
        upstream.update(settings, "--space-needed", str(10**18))


@pytest.mark.skipif(sys.platform == "win32", reason="Windows ends it without telling it")
def test_stopped_on_purpose_is_no_failure(settings: Settings, upstream: Upstream) -> None:
    is_asked, is_stopped = Event(), Event()

    def wait() -> None:
        is_asked.set()
        is_stopped.wait(10)

    upstream.on_request = wait
    with upstream.start_update(settings) as process:
        assert is_asked.wait(10)
        process.terminate()
        assert process.wait(10) == 1
        is_stopped.set()
    status = read_status(settings)
    assert (status.failures, status.error, status.is_running) == (0, None, False)
    assert next_update(status) <= now()


def test_killed(settings: Settings, upstream: Upstream) -> None:
    is_asked, is_killed = Event(), Event()

    def wait() -> None:
        is_asked.set()
        is_killed.wait(10)

    upstream.on_request = wait
    with upstream.start_update(settings) as process:
        assert is_asked.wait(10)
        process.kill()
        process.wait(10)
        is_killed.set()
    status = read_status(settings)
    assert (status.failures, status.error) == (1, "The last update was interrupted.")
    upstream.update(settings)
    assert names(settings, NUTELLA) == ["Nutella"]


def test_one_at_a_time(settings: Settings, upstream: Upstream) -> None:
    seen: list[bool] = []

    def try_again() -> None:
        seen.append(read_status(settings).is_running)
        with pytest.raises(UpdateFailed, match="running already"):
            upstream.update(settings)

    upstream.on_request = try_again
    upstream.update(settings)
    assert seen and all(seen)


def test_repeated_barcodes(settings: Settings, upstream: Upstream) -> None:
    """The first import only finds them at the end."""
    upstream.export = [
        line(NUTELLA, "First", modified=1000),
        line(SPAGHETTI, "Spaghetti"),
        line(NUTELLA, "Newest", modified=3000),
        line(NUTELLA, "Older", modified=2000),
        line("0" + SPAGHETTI, "Last of equals"),
        line(UNKNOWN, "Other"),
        line(NUTELLA, "Oldest", modified=1),
    ]
    assert upstream.update(settings) == "Open Food Facts: 3 products\n"
    expected = ["Newest", "Last of equals", "Other"]
    assert names(settings, NUTELLA, SPAGHETTI, UNKNOWN) == expected
    # The next change still finds them.
    upstream.changes.append([{"code": UNKNOWN, "last_modified_t": 1000, "product_name": "Changed"}])
    assert upstream.update(settings) == "Open Food Facts: 3 products\n"
    assert names(settings, UNKNOWN) == ["Changed"]


def test_the_first_import_is_not_used_before_its_end(
    settings: Settings, upstream: Upstream
) -> None:
    seen: list[object] = []

    def look() -> None:
        # The export is complete before the changes are asked for.
        is_change = bool(upstream.ranges)
        seen.append((is_change, NUTELLA in find(settings, [NUTELLA])))

    upstream.changes[3] = [{"code": SPAGHETTI}]
    upstream.on_request = look
    upstream.update(settings)
    assert seen == [(False, False), (False, False), (True, True)]


def test_copy_of_an_older_version_is_updated(settings: Settings, upstream: Upstream) -> None:
    """Python made them, with a constraint in the place of the index."""
    upstream.update(settings)
    with closing(sqlite3.connect(settings.openfoodfacts_path)) as db:
        (table,) = db.execute("SELECT sql FROM sqlite_master WHERE name = 'products'").fetchone()
        db.executescript(
            f"""ALTER TABLE products RENAME TO before; DROP INDEX products_code;
            {table.replace("code VARCHAR NOT NULL", "code VARCHAR NOT NULL UNIQUE")};
            INSERT INTO products SELECT * FROM before; DROP TABLE before"""
        )
    upstream.changes.append([{"code": NUTELLA, "last_modified_t": 2000, "product_name": "New"}])
    upstream.requests.clear()
    upstream.update(settings)
    assert upstream.requests == ["index.txt", upstream.name(4)]
    assert names(settings, NUTELLA) == ["New"]


def test_endless_line(settings: Settings, upstream: Upstream) -> None:
    """Of an attacker: in memory, a line can be many times as long."""
    upstream.changes[3] = [{"code": NUTELLA, "x": [[]] * 2_000_000}]
    with pytest.raises(UpdateFailed, match="a line does not end"):
        upstream.update(settings)


def test_damaged_copy_is_made_again(settings: Settings, upstream: Upstream) -> None:
    settings.openfoodfacts_path.write_bytes(b"This is not a database. " * 100)
    assert find(settings, [NUTELLA]) == {}
    assert read_status(settings) == Status()
    upstream.update(settings)
    assert names(settings, NUTELLA) == ["Nutella"]


def test_shared_downloads(settings: Settings, upstream: Upstream, tmp_path: Path) -> None:
    """The export is downloaded once, also for servers that start with nothing."""
    folder = tmp_path / "downloads"
    export = folder / "en.openfoodfacts.org.products.csv.gz"
    options = ("--downloads", str(folder))
    upstream.break_at = [40]
    upstream.changes[3] = [{"code": SPAGHETTI, "last_modified_t": 5, "product_name": "Spaghetti"}]
    upstream.update(settings, *options)
    assert upstream.ranges == [None, "bytes=40-"]
    assert export.stat().st_mtime == EXPORTED.timestamp()

    upstream.requests.clear()
    settings.openfoodfacts_path.unlink()
    upstream.update(settings, *options)
    assert upstream.requests == ["index.txt", upstream.name(3)]
    assert names(settings, NUTELLA, SPAGHETTI) == ["Nutella", "Spaghetti"]
    assert read_status(settings).covered_until == EXPORTED
    assert list(folder.iterdir()) == [export]


def test_shared_downloads_are_kept_up_to_date(
    settings: Settings, upstream: Upstream, tmp_path: Path
) -> None:
    """As soon as changes are missing since then, even if this copy has them."""
    folder = tmp_path / "downloads"
    export = folder / "en.openfoodfacts.org.products.csv.gz"
    options = ("--downloads", str(folder))
    upstream.update(settings, *options)
    abandoned, running = (folder / f"{export.name}.{n}.part" for n in (1, 2))
    for path in (abandoned, running):
        path.write_bytes(b"x")
    long_ago = now().timestamp() - 2 * DAY
    os.utime(abandoned, (long_ago, long_ago))

    os.utime(export, (START, START))
    upstream.requests.clear()
    upstream.update(settings, *options)
    assert upstream.requests == ["index.txt", export.name]
    assert export.stat().st_mtime == EXPORTED.timestamp()
    assert sorted(folder.iterdir()) == [export, running]

    # Without a copy, an outdated one is not used either.
    os.utime(export, (START, START))
    settings.openfoodfacts_path.unlink()
    upstream.requests.clear()
    upstream.update(settings, *options)
    assert upstream.requests == ["index.txt", export.name, upstream.name(3)]


def test_damaged_download_is_replaced(
    settings: Settings, upstream: Upstream, tmp_path: Path
) -> None:
    export = tmp_path / "downloads" / "en.openfoodfacts.org.products.csv.gz"
    options = ("--downloads", str(export.parent))
    export.parent.mkdir()
    export.write_bytes(b"This is not compressed.")
    os.utime(export, (EXPORTED.timestamp(), EXPORTED.timestamp()))
    with pytest.raises(UpdateFailed, match="The file is damaged"):
        upstream.update(settings, *options)
    upstream.update(settings, *options)
    assert names(settings, NUTELLA) == ["Nutella"]


def test_failed_download_leaves_nothing(
    settings: Settings, upstream: Upstream, tmp_path: Path
) -> None:
    folder = tmp_path / "downloads"
    options = ("--downloads", str(folder))
    with pytest.raises(UpdateFailed, match="not enough space"):
        upstream.update(settings, *options, "--space-needed", str(1 << 60))
    upstream.break_at = [40] + [0] * 7
    with pytest.raises(UpdateFailed, match="The download failed"):
        upstream.update(settings, *options)
    assert list(folder.iterdir()) == []


# Converting


def test_values_of_the_export(settings: Settings, upstream: Upstream) -> None:
    picture = "https://images.openfoodfacts.org/images/products/301/762/042/2003/front_en.5.200.jpg"
    upstream.export = [
        line(
            NUTELLA,
            '"The ""best"" spread"',
            brands="Ferrero,Other",
            quantity="400 g (2 pots)",
            product_quantity="400",
            categories_tags="en:spreads,en:sweet-spreads",
            packaging_tags="en:jar,en:glass",
            image_small_url=picture,
            fat_100g="1e999",
        ),
        "too\tfew",
        line("not a barcode", "Nothing"),
        line(UNKNOWN, '"broken'),
        line(SPAGHETTI, "Spaghetti", modified=10**30),
    ]
    upstream.update(settings)
    assert read_status(settings).count == 2
    info = openfoodfacts.to_product_info(NUTELLA, find(settings, [NUTELLA])[NUTELLA])
    assert info.name == 'The "best" spread'
    assert info.brand == "Ferrero"
    assert info.size == Size(value=400, unit=SizeUnit.GRAM)
    assert info.categories == ["Spreads", "Sweet spreads"]
    assert info.shape == PackageShape.JAR
    assert info.picture


def test_values_of_the_changes(settings: Settings, upstream: Upstream) -> None:
    changed: dict[str, Any] = {
        "code": NUTELLA,
        "last_modified_t": 2000,
        "lang": "fr",
        "product_name": "",
        "product_name_fr": "P\u00e2te \ud800",
        "product_quantity": 750,
        "product_quantity_unit": "ml",
        "categories_tags": ["en:spreads", 5],
        "packagings": [{"shape": "en:jar", "material": "en:glass", "recycling": "x"}, "?"],
        "images": {"selected": {"front": {"de": {"rev": 1}, "fr": {"rev": "7"}}}},
        "nutrition": {"aggregated_set": {"per": "100g", "nutrients": {"fat": {"value": 30.9}}}},
    }
    upstream.changes[3] = [changed, {"code": SPAGHETTI, "images": [], "nutrition": 3}]
    upstream.update(settings)
    payload = find(settings, [NUTELLA])[NUTELLA]
    info = openfoodfacts.to_product_info(NUTELLA, payload)
    assert info.name == "Pâte ?"
    assert info.size == Size(value=750, unit=SizeUnit.MILLILITRE)
    assert info.shape == PackageShape.JAR
    assert openfoodfacts.picture_url(payload) == (
        "https://images.openfoodfacts.org/images/products/301/762/042/2003/front_fr.7.200.jpg"
    )
    assert SPAGHETTI in find(settings, [SPAGHETTI])


@pytest.mark.parametrize("quantity", ["10 Stück", "6 œufs", "12 pièces", "6 αυγά"])
def test_pieces_are_no_unit_of_the_amount(
    settings: Settings, upstream: Upstream, quantity: str
) -> None:
    """The copy keeps the text, so pieces are found without another import."""
    upstream.export = [line(NUTELLA, "Eggs", quantity=quantity, product_quantity="6")]
    upstream.update(settings)
    payload = find(settings, [NUTELLA])[NUTELLA]
    assert payload["quantity"] == quantity
    assert "product_quantity_unit" not in payload
    size = openfoodfacts.to_product_info(NUTELLA, payload).size
    assert size and size.unit == SizeUnit.PIECES


# Using it


def test_lookup_does_not_ask_the_api(
    db: Connection, settings: Settings, upstream: Upstream, monkeypatch: pytest.MonkeyPatch
) -> None:
    named = {"code": NUTELLA, "last_modified_t": 1000, "product_name": "Nutella"}
    upstream.changes.append([named])
    asked: list[str] = []

    def answer(request: httpx2.Request) -> httpx2.Response:
        asked.append(request.url.path.rpartition("/")[2])
        return httpx2.Response(404, json={"status": 0})

    api = openfoodfacts.Client(httpx2.MockTransport(answer))
    monkeypatch.setattr(openfoodfacts, "client", api)
    # Not found is remembered, but the copy may know it later.
    assert look_up(db, HOUSEHOLD_ID, settings, NUTELLA).status == LookupStatus.NOT_FOUND
    upstream.update(settings)
    result = look_up(db, HOUSEHOLD_ID, settings, NUTELLA)
    assert result.status == LookupStatus.FOUND
    assert result.info and result.info.name == "Nutella"
    assert look_up(db, HOUSEHOLD_ID, settings, UNKNOWN).status == LookupStatus.NOT_FOUND
    assert asked == [NUTELLA, UNKNOWN]


@pytest.mark.parametrize("original", ["Mandelspekulatius", ""])
def test_original_name_comes_from_the_api(
    db: Connection,
    settings: Settings,
    upstream: Upstream,
    monkeypatch: pytest.MonkeyPatch,
    original: str,
) -> None:
    """The export only has the English one."""
    answers = [
        httpx2.Response(503),
        httpx2.Response(
            200, json={"status": 1, "product": {"code": NUTELLA, "product_name": original}}
        ),
    ]
    clock = [0.0]
    api = openfoodfacts.Client(
        httpx2.MockTransport(lambda request: answers.pop(0)), clock=lambda: clock[0]
    )
    monkeypatch.setattr(openfoodfacts, "client", api)
    upstream.update(settings)

    def name() -> str | None:
        result = look_up(db, HOUSEHOLD_ID, settings, NUTELLA)
        return result.info.name if result.info else None

    # The English one has to do while there is no answer.
    assert name() == "Nutella"
    clock[0] += 60
    expected = original or None
    assert name() == expected
    # Asked only once. The next update of the copy does not undo it.
    assert name() == expected
    assert not answers
    refresh_records(db, settings)
    assert name() == (original or "Nutella")


def test_records_in_use_are_refreshed(
    db: Connection, settings: Settings, upstream: Upstream
) -> None:
    from_api = {"product_name": "Old", "packagings": [{"shape": "en:jar"}]}
    with transaction(db):
        for code in (NUTELLA, UNKNOWN):
            db.execute(
                insert(source_records).values(
                    source=openfoodfacts.SOURCE,
                    code=code,
                    payload=from_api,
                    fetched_at=now() - timedelta(days=40),
                )
            )
    upstream.update(settings)
    refresh_records(db, settings)
    rows = db.execute(select(source_records.c.code, source_records.c.payload))
    payloads = {row.code: row.payload for row in rows}
    assert payloads[NUTELLA]["quantity"] == "400 g"
    # What the export does not have is kept, and so is the name, which is only English there.
    assert payloads[NUTELLA] | from_api == payloads[NUTELLA]
    assert payloads[UNKNOWN] == from_api


def test_search_for_receipts(settings: Settings, upstream: Upstream) -> None:
    """Folded like receipts write names, by the importer and by the server alike."""
    upstream.export = [
        line(NUTELLA, "Nuss-Nougat-Creme", brands="Ferrero"),
        line(SPAGHETTI, "Natur Radler", brands="Gösser"),
        line(UNKNOWN, "Märzen", brands="Gösser"),
    ]
    assert offcopy.search(settings, ["goess"], 3) == []  # No copy yet.
    upstream.update(settings)

    def codes(*words: str) -> list[str]:
        return [row["code"] for row in offcopy.search(settings, words, 3)]

    assert codes("goess", "radl") == [SPAGHETTI]
    assert codes("goesser", "maer") == [UNKNOWN]
    assert sorted(codes("goess")) == sorted([SPAGHETTI, UNKNOWN])
    # Words at the end that nothing has are left out.
    assert codes("nuss", "nougat", "glas") == [NUTELLA]
    assert codes("xyz") == []
    assert receipts.searching_copy(settings)(["goess", "radl"], 3) == [
        receipts.Found(SPAGHETTI, "Gösser", "Natur Radler", None)
    ]

    # Kept up to date by the changes.
    radler = {"product_name": "Radler", "brands": "Gösser"}
    upstream.changes.append([{"code": UNKNOWN, "last_modified_t": 2000, **radler}])
    upstream.update(settings)
    assert sorted(codes("goess", "radl")) == sorted([SPAGHETTI, UNKNOWN])
    assert codes("maer") == []


def test_search_in_a_copy_without_index(settings: Settings, upstream: Upstream) -> None:
    upstream.update(settings)
    with closing(sqlite3.connect(settings.openfoodfacts_path)) as db:
        db.execute("DROP TABLE names")
    assert offcopy.search(settings, ["nutella"], 3) == []


# As a process


def test_command_line(
    settings: Settings, upstream: Upstream, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    called: list[object] = []
    monkeypatch.setattr("os.execv", lambda *command: called.append(command))  # pyright: ignore[reportUnknownLambdaType, reportUnknownArgumentType]
    monkeypatch.setenv("TINKEEPER_DATA_DIR", str(tmp_path))
    monkeypatch.setenv("TINKEEPER_OPENFOODFACTS_IMPORTER", str(IMPORTER))
    assert CliRunner().invoke(cli.app, ["update-openfoodfacts"]).exit_code == 0
    assert called == [(str(IMPORTER), [str(IMPORTER), str(settings.openfoodfacts_path)])]
    monkeypatch.setenv("TINKEEPER_OPENFOODFACTS_DOWNLOADS", "")
    assert Settings().openfoodfacts_downloads is None
    monkeypatch.setenv("TINKEEPER_OPENFOODFACTS_DOWNLOADS", "/downloads")
    assert CliRunner().invoke(cli.app, ["update-openfoodfacts"]).exit_code == 0
    path = str(settings.openfoodfacts_path)
    assert called[1] == (str(IMPORTER), [str(IMPORTER), path, "--downloads", "/downloads"])
    monkeypatch.setenv("TINKEEPER_OPENFOODFACTS_IMPORTER", "missing")
    result = CliRunner().invoke(cli.app, ["update-openfoodfacts"])
    assert (result.exit_code, "There is no missing" in result.output) == (1, True)


# When


def test_next_update() -> None:
    assert next_update(Status()) <= now()
    done = now() - timedelta(hours=3)
    assert next_update(Status(updated_at=done)) == done + timedelta(days=1)
    failed = [next_update(Status(failures=n, started_at=done)) - done for n in (1, 2, 3, 50)]
    assert failed == [
        timedelta(minutes=10),
        timedelta(minutes=20),
        timedelta(minutes=40),
        timedelta(days=1),
    ]


needs_sh = pytest.mark.skipif(
    sys.platform == "win32", reason="A shell script takes the place of the import"
)


@needs_sh
def test_updater(settings: Settings, tmp_path: Path) -> None:
    """With another program in place of the import."""
    script = tmp_path / "importer"
    script.write_text(f'#!/bin/sh\necho "$@" >> {tmp_path}/started\n')
    script.chmod(0o755)
    settings.openfoodfacts_importer = str(script)
    updated = Event()
    updater = offcopy.Updater(settings, updated.set)
    updater.start()
    try:
        assert updated.wait(10)
        updated.clear()
        updater.request()
        assert updated.wait(10)
    finally:
        updater.stop()
    assert (tmp_path / "started").read_text() == f"{settings.openfoodfacts_path}\n" * 2


@needs_sh
def test_importer_gets_the_contact_address(settings: Settings, tmp_path: Path) -> None:
    script = tmp_path / "importer"
    script.write_text(f'#!/bin/sh\necho "$TINKEEPER_OPENFOODFACTS_CONTACT" > {tmp_path}/contact\n')
    script.chmod(0o755)
    settings.openfoodfacts_importer = str(script)
    updated = Event()
    updater = offcopy.Updater(settings, updated.set)
    updater.start()
    try:
        assert updated.wait(10)
    finally:
        updater.stop()
    assert (tmp_path / "contact").read_text() == f"{CONTACT}\n"


@needs_sh
def test_stopping_ends_the_import(settings: Settings, tmp_path: Path) -> None:
    script = tmp_path / "importer"
    script.write_text(f"#!/bin/sh\ntouch {tmp_path}/started\nexec sleep 60\n")
    script.chmod(0o755)
    settings.openfoodfacts_importer = str(script)
    updater = offcopy.Updater(settings, lambda: None)
    updater.start()
    for _ in range(1000):
        if (tmp_path / "started").exists():
            break
        Event().wait(0.01)
    begin = datetime.now()
    updater.stop()
    assert datetime.now() - begin < timedelta(seconds=10)


def test_server_page(
    settings: Settings, upstream: Upstream, monkeypatch: pytest.MonkeyPatch
) -> None:
    from tinkeeper.app import create_app

    monkeypatch.setattr(offcopy.Updater, "_update", lambda self: False)  # pyright: ignore[reportUnknownLambdaType, reportUnknownArgumentType]
    origin = {"Origin": "http://testserver"}
    with TestClient(create_app(settings), headers=origin) as admin:
        admin.post("/login", data={"name": "Ada", "household": "Demo", "is_server_admin": "true"})
        page = admin.get("/server").text
        assert "There is no complete local copy yet" in page and "Import now" in page
        upstream.update(settings)
        page = admin.get("/server").text
        assert "The local copy has 1 products" in page
        page = admin.post("/server/open-food-facts/update").text
        assert "The update was started." in page


@pytest.mark.parametrize("has_copy", [True, False])
def test_server_page_without_a_contact_address(
    settings: Settings, monkeypatch: pytest.MonkeyPatch, has_copy: bool
) -> None:
    from tinkeeper.app import create_app

    monkeypatch.setattr(offcopy.Updater, "_update", lambda self: False)  # pyright: ignore[reportUnknownLambdaType, reportUnknownArgumentType]
    settings.openfoodfacts_copy = has_copy
    address, settings.openfoodfacts_contact = settings.openfoodfacts_contact, None
    origin = {"Origin": "http://testserver"}
    app = create_app(settings)
    member = TestClient(app, headers=origin)
    with TestClient(app, headers=origin) as admin:
        admin.post("/login", data={"name": "Ada", "household": "Demo", "is_server_admin": "true"})
        member.post("/login", data={"name": "Ben", "household": "Demo", "is_admin": "true"})
        page = admin.get("/server").text
        assert "set TINKEEPER_OPENFOODFACTS_CONTACT" in page
        assert "looked up with the Open Food Facts API" not in page
        assert member.get("/server").status_code == 403
        for path in ("/server", "/settings", "/", "/inbox", "/scan"):
            assert "OPENFOODFACTS_CONTACT" not in member.get(path).text
        settings.openfoodfacts_contact = address
        page = admin.get("/server").text
        assert "OPENFOODFACTS_CONTACT" not in page
        assert "looked up with the Open Food Facts API" in page

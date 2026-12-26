"""The local copy of Open Food Facts, filled from made-up exports. ``test_product_files.py`` fills
it from the product files, as real servers do unless there are none."""

import sqlite3
import sys
from contextlib import closing
from datetime import datetime, timedelta
from pathlib import Path
from threading import Event
from typing import Any

import httpx2
import pytest
from conftest import CONTACT
from fastapi.testclient import TestClient
from sqlalchemy import Connection, insert, select
from typer.testing import CliRunner
from upstream import (
    EXPORT,
    EXPORTED,
    IMPORTER,
    NUTELLA,
    SPAGHETTI,
    UNKNOWN,
    UpdateFailed,
    Upstream,
    record,
)

from tinkeeper import cli, offcopy, openfoodfacts, receipts
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import transaction
from tinkeeper.demo import HOUSEHOLD_ID
from tinkeeper.models import LookupStatus, PackageShape, Size, SizeUnit
from tinkeeper.offcopy import Status, find, next_update, read_status
from tinkeeper.products import look_up, refresh_records
from tinkeeper.schema import source_records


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
    assert upstream.requests == ["world-v1", "index.txt", EXPORT, upstream.name(3)]
    status = read_status(settings)
    assert (status.count, status.failures, status.error) == (2, 0, None)
    assert status.covered_until == EXPORTED
    assert not status.is_running


@pytest.mark.parametrize(
    ("contact", "sender"),
    [
        (CONTACT, "Tinkeeper/0.1 (cook@example.com)"),
        ("", f"Tinkeeper/0.1 ({openfoodfacts.PROJECT})"),
        (None, f"Tinkeeper/0.1 ({openfoodfacts.PROJECT})"),
    ],
)
def test_contact_address(
    settings: Settings,
    upstream: Upstream,
    monkeypatch: pytest.MonkeyPatch,
    contact: str | None,
    sender: str,
) -> None:
    """Open Food Facts gets the page of the project if there is none."""
    if contact is None:
        monkeypatch.delenv("TINKEEPER_OPENFOODFACTS_CONTACT", raising=False)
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
    assert upstream.requests == ["world-v1", "index.txt"]

    upstream.changes.append([{"code": NUTELLA, "last_modified_t": 2000, "product_name": "New"}])
    upstream.update(settings)
    assert upstream.requests[2:] == ["world-v1", "index.txt", upstream.name(4)]
    assert names(settings, NUTELLA) == ["New"]


def test_missed_changes_need_the_export(settings: Settings, upstream: Upstream) -> None:
    upstream.update(settings)
    upstream.changes += [[], [], []]
    upstream.first = 5
    upstream.requests.clear()
    # The export is still the old one, so the changes after it cannot be applied either.
    upstream.update(settings)
    assert upstream.requests[2] == EXPORT
    assert names(settings, NUTELLA) == ["Nutella"]


def test_older_record_does_not_replace_newer(settings: Settings, upstream: Upstream) -> None:
    upstream.changes[3] = [
        {"code": NUTELLA, "last_modified_t": 2000, "product_name": "New"},
        {"code": NUTELLA, "last_modified_t": 1999, "product_name": "Old"},
    ]
    upstream.update(settings)
    assert names(settings, NUTELLA) == ["New"]


def test_connection_breaks(settings: Settings, upstream: Upstream) -> None:
    upstream.export += [record(SPAGHETTI, "Spaghetti")]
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
        record(NUTELLA, "First", modified=1000),
        record(SPAGHETTI, "Spaghetti"),
        record(NUTELLA, "Newest", modified=3000),
        record(NUTELLA, "Older", modified=2000),
        record("0" + SPAGHETTI, "Last of equals"),
        record(UNKNOWN, "Other"),
        record(NUTELLA, "Oldest", modified=1),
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
        # All products are complete before the changes are asked for.
        is_change = bool(upstream.ranges)
        seen.append((is_change, NUTELLA in find(settings, [NUTELLA])))

    upstream.changes[3] = [{"code": SPAGHETTI}]
    upstream.on_request = look
    upstream.update(settings)
    assert seen[-2:] == [(False, False), (True, True)]


def test_copy_of_an_older_version_is_made_again(settings: Settings, upstream: Upstream) -> None:
    upstream.update(settings)
    with closing(sqlite3.connect(settings.openfoodfacts_path)) as db:
        # The server must not fail either, or it would never start the import.
        db.execute("ALTER TABLE state DROP COLUMN count")
        db.execute("ALTER TABLE products DROP COLUMN lang")
        db.execute("PRAGMA user_version = 2")
    assert read_status(settings) == Status()
    assert find(settings, [NUTELLA]) == {}
    assert offcopy.search(settings, ["nutella"], 3) == []
    upstream.requests.clear()
    upstream.update(settings)
    assert EXPORT in upstream.requests
    assert names(settings, NUTELLA) == ["Nutella"]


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


# Converting


def test_values(settings: Settings, upstream: Upstream) -> None:
    changed: dict[str, Any] = {
        "code": NUTELLA,
        "last_modified_t": 2000,
        "lang": "fr",
        "product_name": "",
        "product_name_fr": "P\u00e2te \ud800",
        "product_name_it": "Crema",
        "product_quantity": 750,
        "product_quantity_unit": "ml",
        "categories_tags": ["en:spreads", 5],
        "packagings": [{"shape": "en:jar", "material": "en:glass", "recycling": "x"}, "?"],
        "images": {"selected": {"front": {"de": {"rev": 1}, "fr": {"rev": "7"}}}},
    }
    upstream.export = [
        changed,
        {"code": "not a barcode"},
        {"code": SPAGHETTI, "images": [], "packagings": 3},
    ]
    upstream.update(settings)
    assert read_status(settings).count == 2
    payload = find(settings, [NUTELLA])[NUTELLA]
    info = openfoodfacts.to_product_info(NUTELLA, payload)
    assert info.name == "Pâte ?"
    assert payload["product_name_it"] == "Crema"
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
    upstream.export = [record(NUTELLA, "Eggs", quantity=quantity, product_quantity="6")]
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
    assert payloads[NUTELLA]["product_name"] == "Nutella"
    # What the copy does not have is kept.
    assert payloads[NUTELLA]["packagings"] == from_api["packagings"]
    assert payloads[UNKNOWN] == from_api


def test_search_for_receipts(settings: Settings, upstream: Upstream) -> None:
    """Folded like receipts write names, by the importer and by the server alike."""
    upstream.export = [
        record(NUTELLA, "Nuss-Nougat-Creme", brands="Ferrero"),
        record(SPAGHETTI, "Natur Radler", brands="Gösser"),
        record(UNKNOWN, "Märzen", brands="Gösser"),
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


def test_search_with_barcodes_of_one_shop(settings: Settings, upstream: Upstream) -> None:
    """Last, as they cannot be stored, but first for weighed food. Each name only once."""
    bunches = ["2230191002240", "2032440001949"]
    upstream.export = [
        record(bunches[0], "Banane Chiquita", brands="Chiquita"),
        record(bunches[1], "Banane", brands="Chiquita"),
        record(UNKNOWN, "Banane Chiquita", brands="Chiquita"),
        record("00126007", "Bananenchips Chiquita"),
    ]
    upstream.update(settings)

    def codes(limit: int, weighed: bool) -> list[str]:
        found = offcopy.search(settings, ["banane", "chiquita"], limit, weighed)
        return [row["code"] for row in found]

    packaged, loose, package_of_shop = codes(4, weighed=False)
    assert packaged == UNKNOWN
    assert loose in bunches
    assert package_of_shop == "00126007"
    assert codes(4, weighed=True) == [loose, UNKNOWN, package_of_shop]
    assert codes(1, weighed=False) == [UNKNOWN]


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
def test_importer_gets_the_contact_address(
    settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("TINKEEPER_OPENFOODFACTS_CONTACT", CONTACT)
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

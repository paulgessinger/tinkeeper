"""The local copy of Open Food Facts, filled from made-up exports."""

import gzip
import json
import sys
from collections.abc import Callable
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any

import httpx2
import pytest
from fastapi.testclient import TestClient
from sqlalchemy import Connection, insert, select

from tinkeeper import offcopy, openfoodfacts
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import transaction
from tinkeeper.demo import HOUSEHOLD_ID
from tinkeeper.models import LookupStatus, PackageShape, Size, SizeUnit
from tinkeeper.offcopy import Status, UpdateFailed, find, next_update, read_status, run_update
from tinkeeper.products import look_up, refresh_records
from tinkeeper.schema import source_records

NUTELLA = "3017620422003"
SPAGHETTI = "8076800195057"
UNKNOWN = "4000000002741"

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


class Upstream:
    """The files of Open Food Facts. The changes are one file per day, from ``START``."""

    def __init__(self) -> None:
        self.export = [line(NUTELLA, "Nutella", quantity="400 g", product_quantity="400")]
        self.changes: list[list[dict[str, Any]]] = [[], [], [], []]
        self.first = 0
        self.break_at: list[int] = []
        self.etag = '"1"'
        self.requests: list[str] = []
        self.ranges: list[str | None] = []
        self.on_request: Callable[[httpx2.Request], None] = lambda request: None

    def name(self, day: int) -> str:
        start = START + day * DAY
        return f"openfoodfacts_products_{start}_{start + DAY}.json.gz"

    def __call__(self, request: httpx2.Request) -> httpx2.Response:
        self.on_request(request)
        name = request.url.path.rpartition("/")[2]
        self.requests.append(name)
        days = range(self.first, len(self.changes))
        if name == "index.txt":
            return httpx2.Response(200, text="".join(f"{self.name(d)}\n" for d in reversed(days)))
        for day in days:
            if name == self.name(day):
                text = "\n".join(json.dumps(record) for record in self.changes[day])
                return httpx2.Response(200, content=iter([gzip.compress(text.encode())]))
        content = gzip.compress("\n".join(["\t".join(HEADER), *self.export, ""]).encode(), mtime=0)
        self.ranges.append(request.headers.get("Range"))
        start = int(request.headers.get("Range", "bytes=0-")[6:-1])
        end = self.break_at.pop(0) if self.break_at else None

        def body() -> Any:
            yield content[start:end]
            if end is not None:
                raise httpx2.ReadError("The connection broke")

        headers = {
            "ETag": self.etag,
            "Last-Modified": EXPORTED.strftime("%a, %d %b %Y %H:%M:%S GMT"),
            "Content-Length": str(len(content) - start),
        }
        return httpx2.Response(206 if start else 200, content=body(), headers=headers)


@pytest.fixture
def upstream() -> Upstream:
    return Upstream()


@pytest.fixture
def http(upstream: Upstream) -> httpx2.Client:
    return httpx2.Client(transport=httpx2.MockTransport(upstream))


@pytest.fixture
def settings(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Settings:
    monkeypatch.setattr(offcopy.time, "sleep", lambda seconds: None)  # pyright: ignore[reportUnknownLambdaType, reportUnknownArgumentType]
    monkeypatch.setattr(offcopy, "SPACE_NEEDED", 0)
    monkeypatch.setattr(offcopy, "CHUNK", 4)
    return Settings(data_dir=tmp_path, dev_login=True, openfoodfacts_copy=True)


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


def test_first_import(settings: Settings, upstream: Upstream, http: httpx2.Client) -> None:
    upstream.changes[3] = [
        {"code": SPAGHETTI, "last_modified_t": 5, "product_name": "Spaghetti"},
        {"code": UNKNOWN, "last_modified_t": 5, "product_name": "Soap", "product_type": "beauty"},
    ]
    run_update(settings, http)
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


def test_only_new_changes(settings: Settings, upstream: Upstream, http: httpx2.Client) -> None:
    run_update(settings, http)
    upstream.requests.clear()
    run_update(settings, http)
    assert upstream.requests == ["index.txt"]

    upstream.changes.append([{"code": NUTELLA, "last_modified_t": 2000, "product_name": "New"}])
    run_update(settings, http)
    assert upstream.requests[1:] == ["index.txt", upstream.name(4)]
    assert names(settings, NUTELLA) == ["New"]


def test_missed_changes_need_the_export(
    settings: Settings, upstream: Upstream, http: httpx2.Client
) -> None:
    run_update(settings, http)
    upstream.changes += [[], [], []]
    upstream.first = 5
    upstream.requests.clear()
    # The export is still the old one, so the changes after it cannot be applied either.
    run_update(settings, http)
    assert upstream.requests[1] == "en.openfoodfacts.org.products.csv.gz"
    assert names(settings, NUTELLA) == ["Nutella"]


def test_older_record_does_not_replace_newer(
    settings: Settings, upstream: Upstream, http: httpx2.Client
) -> None:
    upstream.changes[3] = [
        {"code": NUTELLA, "last_modified_t": 2000, "product_name": "New"},
        {"code": NUTELLA, "last_modified_t": 1999, "product_name": "Old"},
    ]
    run_update(settings, http)
    assert names(settings, NUTELLA) == ["New"]


def test_name_in_the_language_of_the_package(
    settings: Settings, upstream: Upstream, http: httpx2.Client
) -> None:
    """The export only has the English one."""
    run_update(settings, http)
    german = {"product_name": "Nuss-Nougat-Creme", "product_name_en": "Hazelnut spread"}
    upstream.changes.append([{"code": NUTELLA, "last_modified_t": 1000, **german}])
    run_update(settings, http)
    assert names(settings, NUTELLA) == ["Nuss-Nougat-Creme"]


def test_connection_breaks(settings: Settings, upstream: Upstream, http: httpx2.Client) -> None:
    upstream.export += [line(SPAGHETTI, "Spaghetti")]
    upstream.break_at = [20, 5, 30]
    run_update(settings, http)
    assert names(settings, NUTELLA, SPAGHETTI) == ["Nutella", "Spaghetti"]
    assert upstream.ranges == [None, "bytes=20-", "bytes=20-", "bytes=28-"]


def test_file_replaced_during_download(
    settings: Settings, upstream: Upstream, http: httpx2.Client
) -> None:
    upstream.break_at = [20]

    def replace(request: httpx2.Request) -> None:
        if "Range" in request.headers:
            upstream.etag = '"2"'

    upstream.on_request = replace
    with pytest.raises(UpdateFailed, match="replaced"):
        run_update(settings, http)
    status = read_status(settings)
    assert (status.failures, status.covered_until) == (1, None)
    assert "replaced" in (status.error or "")
    run_update(settings, http)
    assert read_status(settings).failures == 0


def test_upstream_down(settings: Settings) -> None:
    down = httpx2.Client(transport=httpx2.MockTransport(lambda _: httpx2.Response(503)))
    for _ in range(2):
        with pytest.raises(UpdateFailed, match="503"):
            run_update(settings, down)
    assert read_status(settings).failures == 2


def test_not_enough_space(
    settings: Settings, http: httpx2.Client, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(offcopy, "SPACE_NEEDED", 10**18)
    with pytest.raises(UpdateFailed, match="not enough space"):
        run_update(settings, http)


def test_stopped_on_purpose_is_no_failure(
    settings: Settings, upstream: Upstream, http: httpx2.Client
) -> None:
    def stop(request: httpx2.Request) -> None:
        raise KeyboardInterrupt

    upstream.on_request = stop
    with pytest.raises(KeyboardInterrupt):
        run_update(settings, http)
    status = read_status(settings)
    assert (status.failures, status.error) == (0, None)
    assert next_update(status) <= now()


def test_one_at_a_time(settings: Settings, upstream: Upstream, http: httpx2.Client) -> None:
    seen: list[bool] = []

    def try_again(request: httpx2.Request) -> None:
        seen.append(read_status(settings).is_running)
        with pytest.raises(offcopy.AlreadyRunning):
            run_update(settings, http)

    upstream.on_request = try_again
    run_update(settings, http)
    assert seen and all(seen)


def test_damaged_copy_is_made_again(settings: Settings, http: httpx2.Client) -> None:
    settings.openfoodfacts_path.write_bytes(b"This is not a database. " * 100)
    assert find(settings, [NUTELLA]) == {}
    assert read_status(settings) == Status()
    run_update(settings, http)
    assert names(settings, NUTELLA) == ["Nutella"]


@pytest.mark.parametrize("content", [b"no gzip", gzip.compress(b"x" * 1000)[:-10]])
def test_damaged_file(content: bytes) -> None:
    with pytest.raises(UpdateFailed, match=r"damaged|incomplete"):
        list(offcopy._lines([content]))  # pyright: ignore[reportPrivateUsage]


def test_lines() -> None:
    text = b"one\n\ntwo\n" + b"3" * 3_000_000 + b"\nlast"
    content = gzip.compress(text[:7]) + gzip.compress(text[7:])
    for size in (1, 100, len(content)):
        chunks = [content[i : i + size] for i in range(0, len(content), size)]
        assert list(offcopy._lines(chunks)) == text.split(b"\n")  # pyright: ignore[reportPrivateUsage]


# Converting


def test_values_of_the_export(settings: Settings, upstream: Upstream, http: httpx2.Client) -> None:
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
    run_update(settings, http)
    assert read_status(settings).count == 2
    info = openfoodfacts.to_product_info(NUTELLA, find(settings, [NUTELLA])[NUTELLA])
    assert info.name == 'The "best" spread'
    assert info.brand == "Ferrero"
    assert info.size == Size(value=400, unit=SizeUnit.GRAM)
    assert info.categories == ["Spreads", "Sweet spreads"]
    assert info.shape == PackageShape.JAR
    assert info.picture


def test_values_of_the_changes(settings: Settings, upstream: Upstream, http: httpx2.Client) -> None:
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
    run_update(settings, http)
    payload = find(settings, [NUTELLA])[NUTELLA]
    info = openfoodfacts.to_product_info(NUTELLA, payload)
    assert info.name == "Pâte ?"
    assert info.size == Size(value=750, unit=SizeUnit.MILLILITRE)
    assert info.shape == PackageShape.JAR
    assert openfoodfacts.picture_url(payload) == (
        "https://images.openfoodfacts.org/images/products/301/762/042/2003/front_fr.7.200.jpg"
    )
    assert SPAGHETTI in find(settings, [SPAGHETTI])


@pytest.mark.parametrize(
    ("quantity", "unit"),
    [("32 oz", "g"), ("12 fl oz (355 ml)", "ml"), ("6 x 1,5 L", "ml"), ("1 l (900 g)", None)],
)
def test_unit(quantity: str, unit: str | None) -> None:
    assert offcopy._unit(quantity) == unit  # pyright: ignore[reportPrivateUsage]


@pytest.mark.parametrize("quantity", ["10 Stück", "6 œufs", "12 pièces", "6 αυγά"])
def test_pieces_are_no_unit_of_the_amount(quantity: str) -> None:
    """The copy keeps the text, so pieces are found without another import."""
    header = ["code", "last_modified_t", "quantity", "product_quantity"]
    line = "\t".join([NUTELLA, "1", quantity, "6"]).encode()
    row = offcopy._from_csv(header, line)  # pyright: ignore[reportPrivateUsage]
    assert row and (row["quantity"], row["unit"]) == (quantity, None)
    payload = {"quantity": row["quantity"], "product_quantity": row["amount"]}
    size = openfoodfacts.to_product_info(NUTELLA, payload).size
    assert size and size.unit == SizeUnit.PIECES


# Using it


def test_lookup_does_not_ask_the_api(
    db: Connection,
    settings: Settings,
    upstream: Upstream,
    http: httpx2.Client,
    monkeypatch: pytest.MonkeyPatch,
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
    run_update(settings, http)
    result = look_up(db, HOUSEHOLD_ID, settings, NUTELLA)
    assert result.status == LookupStatus.FOUND
    assert result.info and result.info.name == "Nutella"
    assert look_up(db, HOUSEHOLD_ID, settings, UNKNOWN).status == LookupStatus.NOT_FOUND
    assert asked == [NUTELLA, UNKNOWN]


@pytest.mark.parametrize("original", ["Mandelspekulatius", ""])
def test_original_name_comes_from_the_api(
    db: Connection,
    settings: Settings,
    http: httpx2.Client,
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
    run_update(settings, http)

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
    db: Connection, settings: Settings, http: httpx2.Client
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
    run_update(settings, http)
    refresh_records(db, settings)
    rows = db.execute(select(source_records.c.code, source_records.c.payload))
    payloads = {row.code: row.payload for row in rows}
    assert payloads[NUTELLA]["quantity"] == "400 g"
    # What the export does not have is kept, and so is the name, which is only English there.
    assert payloads[NUTELLA] | from_api == payloads[NUTELLA]
    assert payloads[UNKNOWN] == from_api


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
def test_updater(settings: Settings, monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    """With another program in place of the import."""
    from threading import Event

    script = tmp_path / "python"
    script.write_text(f'#!/bin/sh\necho "$@" >> {tmp_path}/started\n')
    script.chmod(0o755)
    monkeypatch.setattr(offcopy.sys, "executable", str(script))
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
    assert (tmp_path / "started").read_text() == "-m tinkeeper update-openfoodfacts\n" * 2


@needs_sh
def test_stopping_ends_the_import(
    settings: Settings, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    script = tmp_path / "python"
    script.write_text(f"#!/bin/sh\ntouch {tmp_path}/started\nexec sleep 60\n")
    script.chmod(0o755)
    monkeypatch.setattr(offcopy.sys, "executable", str(script))
    updater = offcopy.Updater(settings, lambda: None)
    updater.start()
    for _ in range(1000):
        if (tmp_path / "started").exists():
            break
        offcopy.Event().wait(0.01)
    begin = datetime.now()
    updater.stop()
    assert datetime.now() - begin < timedelta(seconds=10)


def test_server_page(
    settings: Settings, http: httpx2.Client, monkeypatch: pytest.MonkeyPatch
) -> None:
    from tinkeeper.app import create_app

    monkeypatch.setattr(offcopy.Updater, "_update", lambda self: False)  # pyright: ignore[reportUnknownLambdaType, reportUnknownArgumentType]
    origin = {"Origin": "http://testserver"}
    with TestClient(create_app(settings), headers=origin) as admin:
        admin.post("/login", data={"name": "Ada", "household": "Demo", "is_server_admin": "true"})
        page = admin.get("/server").text
        assert "There is no complete local copy yet" in page and "Import now" in page
        run_update(settings, http)
        page = admin.get("/server").text
        assert "The local copy has 1 products" in page
        page = admin.post("/server/open-food-facts/update").text
        assert "The update was started." in page

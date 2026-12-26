"""Exporting a household, and importing it into an empty one. What the rules do with a file is
tested in `rules/tests/transfer.rs`."""

import asyncio
import json
import re
from collections.abc import Callable, MutableMapping
from contextlib import suppress
from pathlib import Path
from tempfile import TemporaryFile
from typing import Any, BinaryIO, cast
from uuid import UUID, uuid4, uuid5

import pytest
from conftest import TODAY, lot_of
from fastapi import FastAPI
from fastapi.testclient import TestClient
from httpx2 import Response
from phone import Phone, in_database, without_old_records
from sqlalchemy import Connection, select
from starlette.requests import ClientDisconnect
from test_households import add_user, contents, receipt_of, signed_in

from tinkeeper import offcopy, openfoodfacts, schema
from tinkeeper.config import Settings
from tinkeeper.db import copy_database, transaction
from tinkeeper.demo import CELLAR, HOUSEHOLD_ID, PANTRY, demo_id
from tinkeeper.households import create_household
from tinkeeper.routes import web

EGGS, OILS, EGGS_PRODUCT = demo_id("Eggs"), demo_id("Olive oil"), demo_id("Coop Free-range eggs")
OIL, EGGS_CODE = demo_id("Monini Classico"), "4000000000082"


@pytest.fixture
def settings(tmp_path: Path, migrated: Path) -> Settings:
    settings = Settings(data_dir=tmp_path, dev_login=True, public_url="http://localhost:8377")
    copy_database(migrated, settings.database_path)
    return settings


class Home:
    """An administrator of a household"""

    def __init__(self, app: FastAPI, db: Connection, settings: Settings, household_id: UUID):
        self.db, self.id = db, household_id
        with transaction(db):
            self.user_id = add_user(db, household_id)
        self.client = signed_in(app, db, settings, self.user_id)

    def export(self) -> dict[str, Any]:
        self.db.rollback()
        response = self.client.get("/settings/export")
        assert response.status_code == 200, response.text
        return response.json()

    def put(self, file: object, form_id: UUID | None = None) -> Response:
        content = file if isinstance(file, bytes) else json.dumps(file).encode()
        self.db.rollback()
        return self.client.post(
            "/settings/import",
            data={"id": str(form_id or uuid4())},
            files={"file": ("tinkeeper.json", content, "application/json")},
        )

    def api(self, method: str, path: str, body: object = None) -> Any:
        self.db.rollback()
        response = self.client.request(method, f"/api/v1/{path}", json=body)
        assert response.is_success, response.text
        return response.json() if response.content else None


@pytest.fixture
def full(app: FastAPI, client: TestClient, db: Connection, settings: Settings) -> Home:
    """The demo household with something of everything."""
    home = Home(app, db, settings, HOUSEHOLD_ID)

    def event(kind: str, **values: object) -> str:
        event_id = str(uuid4())
        home.api("POST", "events", {"type": kind, "id": event_id} | values)
        return event_id

    use = event("use", lot_id=str(lot_of(8, 0)), count=1)
    event("undo", event_id=use)
    event("move", lot_id=str(lot_of(8, 0)), location_id=str(CELLAR), count=1)
    event("discard", lot_id=str(lot_of(1, 0)), count=1)
    # A bag that is opened, and one that somebody has weighed again
    part = {"value": 200, "unit": "g"}
    event("use", lot_id=str(lot_of(11, 0)), count=1, amount=part)
    event("set_left", lot_id=str(lot_of(11, 2)), count=1, left=part)
    home.api("PATCH", f"products/{OIL}", {"clear": ["brand"], "edits": {"name": "Öl"}})
    home.api("PUT", f"parents/{EGGS}", {
        "name": "Eggs", "default_location_id": str(PANTRY), "asks_for_expiry": True,
        "minimum": {"value": 12, "unit": "pieces"},
    })  # fmt: skip
    # One that was deleted, one that was sorted out, and one that waits
    parent, product, waiting = str(uuid4()), str(uuid4()), str(uuid4())
    values = {"default_location_id": str(PANTRY), "asks_for_expiry": False, "minimum": None}
    home.api("POST", "parents", {"id": parent, "name": "Bread"} | values)
    home.api("POST", "products", {"id": product, "parent_id": parent})
    home.api("DELETE", f"parents/{parent}")
    home.api("POST", "inbox", {"id": waiting, "code": EGGS_CODE, "scans": 2})
    place = {"product_id": str(EGGS_PRODUCT), "location_id": str(PANTRY)}
    home.api("POST", f"inbox/{waiting}/resolve", {"event_id": str(uuid4())} | place)
    home.api("POST", "inbox", {"id": str(uuid4()), "code": EGGS_CODE, "scans": 1})
    # A receipt that is not finished
    first, second = str(uuid4()), str(uuid4())
    receipt = receipt_of(uuid4(), first)
    receipt["lines"] += [receipt["lines"][0] | {"id": second, "text": "BROT"}]
    receipt |= {"chain": "Coop", "date": str(TODAY), "time": "10:15", "number": "7"}
    home.api("POST", "receipts", receipt)
    line = {"line_id": first, "event_id": str(uuid4()), "count": 1} | place
    home.api("POST", f"receipts/{receipt['id']}/put-in", {"lines": [line]})
    return home


@pytest.fixture
def empty(app: FastAPI, db: Connection, settings: Settings) -> Home:
    with transaction(db):
        household_id = create_household(db, "Empty")
    return Home(app, db, settings, household_id)


def stock_in(file: dict[str, Any]) -> list[tuple[str, str, int]]:
    return sorted(
        (product["name"], lot["location"], lot["count"])
        for parent in file["parent_products"]
        for product in parent["products"]
        for lot in product["stock"]
    )


def assert_refused(response: Response, message: str) -> None:
    assert response.status_code == 422, response.text
    found = re.search(r'id="import-problem" role="alert">(.*?)</p>', response.text)
    assert found and message in found[1]


def as_imported(file: dict[str, Any], new_id: Callable[[str], str]) -> dict[str, Any]:
    """With other ids, and names instead of those of people. Without the order of what is not in
    one, or happened at the same time."""
    ids = {person["id"]: person["name"] for person in file["people"]}

    def one(match: re.Match[str]) -> str:
        return ids.get(match[0]) or new_id(match[0])

    text = re.sub(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f-]{22}", one, json.dumps(file))
    changed = json.loads(text)
    for key in ("people", "exported_at", "household"):
        del changed[key]
    parents: list[dict[str, Any]] = changed["parent_products"]
    parents.sort(key=json.dumps)
    changed["inbox"].sort(key=json.dumps)
    for parent in parents:
        parent["products"].sort(key=json.dumps)
        for product in parent["products"]:
            product["stock"].sort(key=json.dumps)
    return changed


# Out


def test_file_can_be_read_by_others(full: Home) -> None:
    file = full.export()
    assert list(file)[:4] == ["format", "version", "household", "exported_at"]
    assert (file["format"], file["version"], file["household"]) == (
        "tinkeeper-household",
        2,
        "Demo",
    )
    assert {place["name"] for place in file["locations"]} >= {"Pantry", "Cellar"}
    eggs = next(it for it in file["parent_products"] if it["name"] == "Eggs")
    assert eggs["default_location"] == "Pantry"
    assert eggs["minimum"] == {"value": 12, "unit": "pieces"}
    (product,) = eggs["products"]
    assert (product["name"], product["brand"]) == ("Free-range eggs", "Coop")
    assert product["barcodes"] == [{"code": EGGS_CODE, "items_per_scan": 1}]
    assert all(set(stock) <= {"count", "location", "expires_on"} for stock in product["stock"])
    stock = full.api("GET", "stock")
    counts = {it["name"]: it["count"] for it in stock["parents"]}
    assert sum(lot["count"] for lot in product["stock"]) == counts["Eggs"]
    assert "Bread" in {it["name"] for it in file["parent_products"] if "deleted_at" in it}
    kinds = {"add", "use", "undo", "move", "discard", "set_left"}
    assert {it["type"] for it in file["history"]} == kinds
    cherries = next(it for it in file["parent_products"] if it["name"] == "Cherries")
    started = [lot for lot in cherries["products"][0]["stock"] if "left" in lot]
    assert sorted((lot["grams"], lot["left"]["value"]) for lot in started) == [
        (450, 200),
        (500, 300),
    ]
    assert [it["amount"] for it in file["history"] if "amount" in it] == [
        {"value": 200, "unit": "g"}
    ]
    assert next(it for it in file["parent_products"] if it["name"] == "Duck eggs")[
        "asks_for_amount"
    ]
    times = [it["made_at"] for it in file["history"]]
    assert times == sorted(times)


def test_nothing_stays_in_the_data_folder(full: Home, settings: Settings) -> None:
    before = set(settings.data_dir.iterdir())
    response = full.client.get("/settings/export")
    assert int(response.headers["content-length"]) == len(response.content)
    assert set(settings.data_dir.iterdir()) == before


@pytest.mark.parametrize("version", ["2.3", "2.4"])
def test_file_is_closed_if_the_browser_stops(version: str) -> None:
    async def receive() -> dict[str, Any]:
        return {"type": "http.disconnect"}

    async def send(message: MutableMapping[str, Any]) -> None:
        if message["type"] == "http.response.body":
            await asyncio.sleep(0.1)
            raise OSError

    with TemporaryFile() as file:
        file.write(b"x" * 200_000)
        file.seek(0)
        response = web.OpenFileResponse(cast(BinaryIO, file), "a.json")
        scope = {"type": "http", "asgi": {"spec_version": version}}
        with suppress(ClientDisconnect):
            asyncio.run(response(scope, receive, send))
        assert file.closed


def test_file_is_for_everyone_who_is_signed_in(app: FastAPI, db: Connection, full: Home) -> None:
    response = full.client.get("/settings/export")
    assert re.fullmatch(
        r'attachment; filename="tinkeeper-\d{4}-\d\d-\d\d\.json"',
        response.headers["content-disposition"],
    )
    assert response.headers["cache-control"] == "no-store"
    with TestClient(app, follow_redirects=False) as stranger:
        assert stranger.get("/settings/export").headers["location"] == "/login"
    with transaction(db):
        db.execute(schema.users.update().values(is_admin=False))
    assert full.export()["parent_products"]
    page = full.client.get("/settings").text
    assert "/settings/export" in page and "/settings/import" not in page


def test_nothing_of_others_or_about_access_is_in_it(full: Home, empty: Home) -> None:
    text = json.dumps(empty.export())
    assert empty.export()["parent_products"] == []
    assert str(empty.user_id) in text and str(full.user_id) not in text
    assert "admin" not in json.dumps(full.export())


# In


def test_everything_comes_back(full: Home, empty: Home, db: Connection) -> None:
    file, before = full.export(), contents(db, HOUSEHOLD_ID)
    form = uuid4()
    response = empty.put(file, form)
    assert (response.status_code, response.headers["location"]) == (303, "/settings?done=imported")
    page = empty.client.get(response.headers["location"]).text
    assert "Everything in the file" in page and 'action="/settings/import"' not in page
    assert contents(db, HOUSEHOLD_ID) == before

    again = empty.export()
    seed = uuid5(empty.id, form.bytes)
    expected = as_imported(file, lambda old: str(uuid5(seed, UUID(old).bytes)))
    assert as_imported(again, lambda same: same) == expected
    old = {it["id"] for it in file["history"]} | {it["id"] for it in file["parent_products"]}
    assert not old & {it["id"] for it in again["history"] + again["parent_products"]}
    for path in ("/", "/history", "/products", "/inbox"):
        assert empty.client.get(path).status_code == 200

    def shown(home: Home) -> list[Any]:
        stock = home.api("GET", "stock")
        keys = ("name", "count", "is_low", "started", "total", "asks_for_amount")
        return [[it[key] for key in keys] for it in stock["parents"]]

    assert shown(empty) == shown(full)
    # The receipt goes on, and is recognised.
    (receipt,) = empty.api("GET", "receipts")
    assert receipt["open_count"] == 1
    # The same person here
    users = db.execute(select(schema.users).where(schema.users.c.household_id == empty.id)).all()
    assert sorted((user.name, user.removed_at is None) for user in users) == [
        ("Demo", False),
        ("Nora", True),
    ]
    assert not any(user.is_admin for user in users if user.name == "Demo")


def test_things_can_be_changed_afterwards(full: Home, empty: Home) -> None:
    assert empty.put(full.export()).status_code == 303
    file = empty.export()
    sorted_out = next(it for it in file["inbox"] if "event_id" in it)
    waiting = empty.api("GET", "stock")["inbox_count"]
    for event_id in (sorted_out["event_id"], file["receipts"][0]["lines"][0]["event_id"]):
        empty.api("POST", "events", {"type": "undo", "id": str(uuid4()), "event_id": event_id})
    # What was undone waits again, as in the household it came from.
    assert empty.api("GET", "stock")["inbox_count"] == waiting + 1
    assert empty.api("GET", "receipts")[0]["open_count"] == 2


def test_back_into_the_same_household(full: Home, db: Connection) -> None:
    """After everything in it was deleted. The ids are still in use for the history."""
    file = full.export()
    for shelf in full.api("GET", "products")["parents"]:
        for product in shelf["products"]:
            for lot in product["lots"]:
                use = {"type": "use", "id": str(uuid4()), "count": lot["count"]}
                full.api("POST", "events", use | {"lot_id": lot["id"]})
        full.api("DELETE", f"parents/{shelf['parent']['id']}")
    for scan in full.export()["inbox"]:
        if not {"event_id", "discarded_at"} & set(scan):
            full.api("DELETE", f"inbox/{scan['id']}")
    assert full.api("GET", "stock")["parents"] == []

    assert full.put(file).status_code == 303
    new = full.export()
    assert stock_in(new) == stock_in(file)
    assert len(new["history"]) > len(file["history"])
    assert len(full.api("GET", "receipts")) == 2


def test_sent_twice(full: Home, empty: Home, db: Connection) -> None:
    file, form = full.export(), uuid4()
    assert empty.put(file, form).status_code == 303
    before = contents(db, empty.id)
    assert empty.put(file, form).status_code == 303
    assert contents(db, empty.id) == before
    assert_refused(empty.put(file), "something in this household already")
    assert contents(db, empty.id) == before


def test_same_form_in_two_households(
    app: FastAPI, full: Home, empty: Home, db: Connection, settings: Settings
) -> None:
    with transaction(db):
        other = create_household(db, "Other")
    file, form = full.export(), uuid4()
    assert empty.put(file, form).status_code == 303
    assert Home(app, db, settings, other).put(file, form).status_code == 303


def test_wrong_files(full: Home, empty: Home, db: Connection) -> None:
    before = contents(db, empty.id)
    file = full.export()
    wrong: list[tuple[object, str]] = [
        (b"", "not a file that Tinkeeper"),
        (b"\xff\xfe\x00", "not a file that Tinkeeper"),
        (b"PK\x03\x04", "not a file that Tinkeeper"),
        (b"[" * 10_000, "not a file that Tinkeeper"),
        (file | {"version": 3}, "newer version"),
        (file | {"locations": []}, "location “"),
        (file | {"people": []}, "refers to a person"),
        (file | {"people": [{"id": str(uuid4()), "name": "<b>" * 100}]}, "&lt;b&gt;"),
    ]
    for content, message in wrong:
        assert_refused(empty.put(content), message)
    nothing = empty.client.post("/settings/import", data={"id": str(uuid4())})
    assert_refused(nothing, "Choose a file")
    assert contents(db, empty.id) == before


def test_byte_order_mark(full: Home, empty: Home) -> None:
    """Some editors add one."""
    assert empty.put(b"\xef\xbb\xbf" + json.dumps(full.export()).encode()).status_code == 303


def test_only_administrators_send_files(full: Home, empty: Home, db: Connection) -> None:
    file = full.export()
    with transaction(db):
        db.execute(schema.users.update().values(is_admin=False))
    assert empty.put(file).status_code == 403
    assert empty.export()["parent_products"] == []


def test_size(empty: Home) -> None:
    assert_refused(empty.put(b" " * 1_000_000), "not a file")
    assert empty.put(b" " * (web.IMPORT_LIMIT + 1)).status_code == 413


def test_large_history(full: Home, empty: Home) -> None:
    """More changes than one statement can have values"""
    file = full.export()
    last = file["history"][0]
    take, put = ([change | {"delta": delta} for change in last["changes"][:1]] for delta in (-1, 1))
    file["history"] += [
        last | {"id": str(uuid4()), "type": kind, "changes": changes}
        for _ in range(12_000)
        for kind, changes in (("use", take), ("add", put))
    ]
    assert len(json.dumps(file)) < web.IMPORT_LIMIT / 2
    assert empty.put(file).status_code == 303
    again = empty.export()
    assert len(again["history"]) == len(file["history"])


def test_reaches_the_phones(
    app: FastAPI, full: Home, empty: Home, db: Connection, settings: Settings
) -> None:
    file = full.export()
    db.rollback()
    phone = Phone(app, settings, empty.user_id)
    phone.sync()
    assert empty.put(file).status_code == 303
    phone.sync()
    assert without_old_records(phone.rows) == in_database(db, empty.id)


# Open Food Facts


def test_what_this_server_does_not_know(
    empty: Home, db: Connection, monkeypatch: pytest.MonkeyPatch
) -> None:
    """The file cannot change what all households see, so it becomes a local edit. What is in the
    copy is used instead."""
    products = [
        {
            "id": str(uuid4()),
            "name": "From the file",
            "size": {"value": 500, "unit": "g"},
            "barcodes": [{"code": code, "items_per_scan": 1}],
            "edits": {},
        }
        for code in ("96385074", "4006381333931")
    ]
    parent = {"id": str(uuid4()), "name": "Pasta", "default_location": "Shed"}
    file = {
        "format": "tinkeeper-household",
        "version": 1,
        "locations": [{"name": "Shed"}],
        "parent_products": [parent | {"products": products}],
    }

    def find(_: Settings, codes: list[str]) -> dict[str, dict[str, Any]]:
        assert sorted(codes) == ["4006381333931", "96385074"]
        return {"96385074": {"product_name": "From the copy", "brands": "Barilla"}}

    monkeypatch.setattr(offcopy, "find", find)
    assert empty.put(file).status_code == 303
    (stored,) = empty.export()["parent_products"]
    of = {it["barcodes"][0]["code"]: it for it in stored["products"]}
    assert (of["96385074"]["name"], of["96385074"]["brand"]) == ("From the copy", "Barilla")
    assert set(of["96385074"]["edits"]) == {"size"}
    assert set(of["4006381333931"]["edits"]) == {"name", "size"}
    codes = select(schema.source_records.c.code).where(
        schema.source_records.c.source == openfoodfacts.SOURCE
    )
    assert "4006381333931" not in set(db.scalars(codes))

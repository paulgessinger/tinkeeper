"""Phones that sync. What becomes of late commands is tested in `test_answers.py` and in
`rules/tests/late.rs`."""

import json
import os
import re
import sqlite3
from collections import Counter
from collections.abc import Callable
from datetime import date, timedelta
from pathlib import Path
from random import Random
from threading import Event, Thread
from typing import Any
from uuid import UUID, uuid4

import httpx2
import pytest
from authenticator import Authenticator, accept
from conftest import TODAY, lot_of
from fastapi import FastAPI
from fastapi.testclient import TestClient
from phone import Json, Phone, in_database, without_old_records
from sqlalchemy import Connection, func, insert, select
from test_households import add_user, signed_in
from tinkeeper_rules import Household, only_known

from tinkeeper import (
    auth,
    invites,
    kept,
    openfoodfacts,
    products,
    receipt_store,
    rules,
    sync,
)
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import copy_database, transaction
from tinkeeper.demo import CELLAR, FREEZER, FRIDGE, HOUSEHOLD_ID, PANTRY, USER_ID, demo_id
from tinkeeper.errors import TinkeeperError
from tinkeeper.households import create_household
from tinkeeper.models import ReceiptCreate, ReceiptPutIn, SyncTable, User
from tinkeeper.schema import commands, event_changes, lots, source_records, users

HOST = "http://localhost:8377"
A = "/api/v1"
JUICE, OIL = demo_id("Rauch Apple juice"), demo_id("Monini Classico")
OILS, EGGS = demo_id("Olive oil"), demo_id("Eggs")
EGGS_PRODUCT, EGGS_CODE = demo_id("Coop Free-range eggs"), "4000000000082"
NEW_CODE = "96385074"


@pytest.fixture
def settings(tmp_path: Path, migrated: Path) -> Settings:
    settings = Settings(data_dir=tmp_path, dev_login=True, public_url=HOST)
    copy_database(migrated, settings.database_path)
    return settings


@pytest.fixture
def phone(app: FastAPI, settings: Settings, db: Connection) -> Phone:
    db.rollback()
    return Phone(app, settings, USER_ID)


@pytest.fixture
def other(app: FastAPI, settings: Settings, db: Connection) -> Phone:
    db.rollback()
    return Phone(app, settings, USER_ID)


@pytest.fixture
def web(app: FastAPI, settings: Settings, db: Connection) -> TestClient:
    """An administrator, on the web and with today's routes."""
    with transaction(db):
        user_id = add_user(db, HOUSEHOLD_ID)
        rules.touch(db, HOUSEHOLD_ID)
    return signed_in(app, db, settings, user_id)


def add(count: int = 1, product_id: UUID = JUICE) -> Json:
    lot = {"product_id": str(product_id), "location_id": str(PANTRY)}
    return {"type": "add", **lot, "count": count}


# One request


def test_the_first_time(phone: Phone, db: Connection) -> None:
    answer = phone.send()
    assert (answer["results"], answer["needs_update"], answer["starts_over"]) == ([], False, True)
    assert answer["position"] == {"change": 0, "id": None, "after": None}
    phone.take_over(answer)
    assert phone.rows == in_database(db, HOUSEHOLD_ID)
    assert {k[0] for k in phone.rows} == {"user", "location", "parent", "product", "lot", "event"}
    # Only what the rules know, and nothing about who may do what
    person = next(row for row in answer["rows"] if row["table"] == "user")
    assert person["row"] == {"id": str(USER_ID), "name": "Demo"}
    assert json.loads(only_known(json.dumps(answer["rows"]))) == answer["rows"]


def test_only_what_is_new(phone: Phone, other: Phone, db: Connection) -> None:
    phone.sync()
    before = phone.position
    assert phone.send() == {
        "results": [],
        "needs_update": False,
        "starts_over": False,
        "rows": [],
        "position": before,
        "user_id": str(USER_ID),
        "device_id": str(phone.id),
    }
    other.sync()
    command_id = other.make(add(2))
    answer = other.send()
    assert answer["results"] == [{"id": command_id, "refusal": None}]
    assert [row["table"] for row in answer["rows"]] == ["lot", "event"]
    assert answer["position"]["change"] == 1
    event = answer["rows"][1]["row"]
    assert (event["device_id"], event["user_id"]) == (str(other.id), str(USER_ID))
    assert phone.send()["rows"] == answer["rows"]


def test_results(phone: Phone, db: Connection) -> None:
    """A refusal does not stop what comes after it, and all stay the same when sent again."""
    phone.sync()
    first = phone.make(add())
    lot = {"product_id": str(JUICE), "location_id": str(FREEZER)}
    second = phone.make({"type": "use", "lot": lot, "count": 1})
    third = phone.make(add())
    answer = phone.send()
    refusal = {"code": "not_enough_stock", "message": "There are not that many left"}
    assert answer["results"] == [
        {"id": first, "refusal": None},
        {"id": second, "refusal": refusal},
        {"id": third, "refusal": None},
    ]
    stored = in_database(db, HOUSEHOLD_ID)
    assert phone.send() == answer
    assert in_database(db, HOUSEHOLD_ID) == stored
    phone.sync()
    assert phone.refused == {second: "not_enough_stock"}


@pytest.mark.parametrize(
    "newer",
    [
        {"content": {"type": "freeze"}},
        {"content": add() | {"opened": True}},
        {"reason": "party"},
        {"id": None},
        {"seen": 2**70},
    ],
)
def test_stops_at_what_is_not_understood(phone: Phone, db: Connection, newer: Json) -> None:
    phone.sync()
    first = phone.make(add())
    phone.make(add(), **newer)
    phone.make(add())
    answer = phone.send()
    assert [result["id"] for result in answer["results"]] == [first]
    assert answer["needs_update"]
    assert phone.send() == answer
    assert db.scalar(select(func.count()).select_from(commands)) == 1
    # The rows still arrive, so that the others are seen.
    assert [row["table"] for row in answer["rows"]] == ["lot", "event"]


def test_one_form_of_a_new_household(app: FastAPI, settings: Settings, db: Connection) -> None:
    """Things that refer to each other, in one request, into a household without anything."""
    with transaction(db):
        household_id = create_household(db, "Next door")
        user_id = add_user(db, household_id)
    phone = Phone(app, settings, user_id)
    phone.sync()
    assert phone.position == {"change": 0, "id": None, "after": None}
    location = next(k[1] for k in phone.rows if k[0] == "location")
    parent, product, item = str(uuid4()), str(uuid4()), str(uuid4())
    settings_of = {"name": "Bread", "default_location_id": location}
    phone.make({"type": "create_parent", "parent_id": parent, **settings_of})
    phone.make({"type": "add_to_inbox", "item_id": item, "code": NEW_CODE, "scans": 2})
    barcode = {"code": NEW_CODE, "items_per_scan": 3}
    phone.make(
        {
            "type": "create_product",
            "product_id": product,
            "parent_id": parent,
            "barcode": barcode,
            "edits": {"brand": "Backhaus"},
        }
    )
    resolve = {"type": "resolve_inbox", "item_id": item, "product_id": product}
    phone.make(resolve | {"location_id": location})
    phone.sync()
    assert phone.refused == {}
    assert phone.rows == in_database(db, household_id)
    assert [row["row"]["count"] for k, row in phone.rows.items() if k[0] == "lot"] == [6]
    assert phone.rows["product", product]["row"]["barcodes"] == [barcode]


def test_locations(phone: Phone, other: Phone, db: Connection) -> None:
    """Of two phones that were without a connection. All rows arrive on both."""
    phone.sync()
    other.sync()
    attic, twin = str(uuid4()), str(uuid4())
    new = {"type": "create_location", "location_id": attic, "name": "Attic"}
    phone.make(new)
    phone.make({"type": "rename_location", "location_id": str(FRIDGE), "name": "Shed"})
    phone.make(add() | {"location_id": attic})
    # The same new one, and names that are free here, but not on the server any more
    other.make(new | {"location_id": twin})
    other.make(add() | {"location_id": twin})
    taken = other.make({"type": "rename_location", "location_id": str(CELLAR), "name": "shed"})
    # Something is put in there by the first one.
    phone.make(add() | {"location_id": str(FRIDGE)})
    other.make({"type": "delete_location", "location_id": str(FRIDGE)})
    phone.sync()
    other.sync()
    phone.sync()
    assert (phone.refused, other.refused) == ({}, {taken: "name_taken"})
    assert phone.rows == other.rows == in_database(db, HOUSEHOLD_ID)
    names = {k[1]: row["row"]["name"] for k, row in phone.rows.items() if k[0] == "location"}
    assert names[attic] == "Attic" and names[str(FRIDGE)] == "Shed" and twin not in names
    in_attic = [
        row["row"]["count"]
        for k, row in phone.rows.items()
        if k[0] == "lot" and row["row"]["location_id"] == attic
    ]
    assert in_attic == [2]


# In parts


def test_in_parts(
    phone: Phone, other: Phone, db: Connection, monkeypatch: pytest.MonkeyPatch
) -> None:
    """While others go on, also with rows that were sent already."""
    monkeypatch.setattr(sync, "ROWS", 7)
    everything = len(in_database(db, HOUSEHOLD_ID))
    other.sync()
    assert other.parts == -(-everything // 7)
    answer = phone.send()
    assert answer["starts_over"] and len(answer["rows"]) == 7
    phone.take_over(answer)
    while not phone.is_complete:
        if phone.parts < 5:
            other.make(add())
            other.make({"type": "edit_parent", "parent_id": str(EGGS), "asks_for_weight": True})
            other.sync()
        answer = phone.send()
        assert len(answer["rows"]) <= 7
        assert not answer["starts_over"]
        phone.take_over(answer)
    assert phone.rows == other.rows == in_database(db, HOUSEHOLD_ID)
    assert phone.position == other.position


def test_a_part_ends_between_tables(phone: Phone, monkeypatch: pytest.MonkeyPatch) -> None:
    """All rows of the demo have the same number, so parts end within it, and once at the end."""
    phone.sync()
    everything = len(phone.rows)
    for size in (1, everything - 1, everything, everything + 1):
        monkeypatch.setattr(sync, "ROWS", size)
        before, phone.rows, phone.position, phone.parts = phone.rows, {}, None, 0
        phone.sync()
        assert phone.rows == before
        assert phone.parts == -(-everything // size)


# A restored backup


def test_restored_backup(
    phone: Phone, other: Phone, db: Connection, settings: Settings, tmp_path: Path
) -> None:
    backup = tmp_path / "backup.sqlite3"
    for each in (phone, other):
        each.make(add())
        each.sync()
    other.sync()
    db.rollback()
    copy_database(settings.database_path, backup)
    lost = phone.make(add(5))
    phone.sync()
    in_time, too_late = other.position, phone.position
    assert in_time and too_late and too_late["change"] == in_time["change"] + 1

    db.rollback()
    with sqlite3.connect(backup) as source, sqlite3.connect(settings.database_path) as target:
        source.backup(target)
    source.close()
    target.close()
    kept.clear()

    # A number that is not there yet
    answer = phone.send()
    assert answer["starts_over"]
    # The same number again, with something else
    other.make(add(1))
    first = other.send()
    assert first["position"]["change"] == too_late["change"]
    assert not first["starts_over"]
    other.take_over(first)
    # In the middle of the parts it is noticed too.
    phone.position = too_late | {"after": {"change": 0, "table": "lot", "id": str(uuid4())}}
    assert phone.send()["starts_over"]
    phone.position = too_late
    phone.sync()
    assert phone.rows == other.rows == in_database(db, HOUSEHOLD_ID)
    assert ("event", lost) not in phone.rows


def test_positions_that_nobody_was_given(phone: Phone, db: Connection) -> None:
    phone.make(add())
    phone.sync()
    right = phone.position
    assert right is not None
    for wrong in (
        right | {"id": str(uuid4())},
        right | {"id": None},
        right | {"change": 0},
        right | {"change": 2**63 - 1},
    ):
        phone.position = wrong
        assert phone.send()["starts_over"], wrong
    for refused in ({"change": 2**63}, {"change": -1}, {"after": {"table": "sessions"}}):
        body = {"position": right | refused}
        assert phone.client.post(A + "/sync", json=body).status_code == 422
    # A place in the future is only a phone that gets nothing.
    place = {"change": 2**62, "table": "lot", "id": str(uuid4())}
    phone.position = right | {"after": place}
    assert phone.send()["rows"] == []


# Limits


def test_too_much_at_once(phone: Phone, db: Connection, monkeypatch: pytest.MonkeyPatch) -> None:
    def never(*_: object) -> None:
        raise AssertionError

    monkeypatch.setattr(rules, "answer", never)
    for _ in range(101):
        phone.make({"type": "undo"})
    assert phone.client.post(A + "/sync", json={"commands": phone.queue}).status_code == 422
    big = {"commands": [{"id": "x" * 40_000}]}
    assert phone.client.post(A + "/sync", json=big).status_code == 413
    wrong = {"commands": ["add"]}
    assert phone.client.post(A + "/sync", json=wrong).status_code == 422


def test_deep_nesting(phone: Phone) -> None:
    """Must not end the process, whatever the answer is."""
    for depth in (100, 200, 1000, 5000):
        text = '{"commands": [{"id": ' + '{"a":' * depth + "1" + "}" * depth + "}]}"
        client = TestClient(phone.client.app, raise_server_exceptions=False)
        client.headers = phone.client.headers
        assert client.post(A + "/sync", content=text).status_code in (200, 422, 500)
    assert phone.send()["starts_over"]


def test_takes_a_break(phone: Phone, db: Connection, monkeypatch: pytest.MonkeyPatch) -> None:
    """After some seconds the phone gets an answer, and sends the rest again."""
    monkeypatch.setattr(sync, "SECONDS", 0.0)
    ids = [phone.make(add()) for _ in range(3)]
    answer = phone.send()
    assert [result["id"] for result in answer["results"]] == ids[:1]
    assert not answer["needs_update"]
    phone.sync()
    assert phone.rows == in_database(db, HOUSEHOLD_ID)


def test_one_at_a_time(phone: Phone, other: Phone, monkeypatch: pytest.MonkeyPatch) -> None:
    started, go_on = Event(), Event()
    answer = rules.answer

    def slow(*args: Any) -> Any:
        started.set()
        assert go_on.wait(10)
        return answer(*args)

    phone.make(add())
    monkeypatch.setattr(rules, "answer", slow)
    thread = Thread(target=phone.sync)
    thread.start()
    try:
        assert started.wait(10)
        second = phone.client.post(A + "/sync", json={})
        assert second.status_code == 429
        assert int(second.headers["Retry-After"]) > 0
        # Others do not have to wait.
        other.sync()
    finally:
        go_on.set()
        thread.join()
    assert phone.is_complete
    phone.sync()


def test_free_again_after_an_error(phone: Phone, monkeypatch: pytest.MonkeyPatch) -> None:
    def fail(*_: object) -> None:
        raise ZeroDivisionError

    phone.make(add())
    with monkeypatch.context() as patch:
        patch.setattr(rules, "answer", fail)
        with pytest.raises(ZeroDivisionError):
            phone.send()
    phone.sync()


# Who it is


def test_needs_an_app_session(phone: Phone, web: TestClient) -> None:
    body: Json = {}
    path = A + "/sync"
    assert web.post(path, json=body, headers={"Authorization": ""}).status_code == 401
    phone.client.delete(A + "/session")
    assert phone.client.post(path, json=body).status_code == 401


def test_nobody_can_send_for_somebody_else(phone: Phone, db: Connection) -> None:
    for more in ({"user_id": str(uuid4())}, {"device_id": str(uuid4())}):
        phone.queue = []
        phone.make(add(), **more)
        assert phone.send()["needs_update"]
    for more in ("user_id", "device_id", "household_id"):
        body = {more: str(uuid4())}
        assert phone.client.post(A + "/sync", json=body).status_code == 422


# Everything that writes. Each has to reach a phone that has synced before.


def form(**values: object) -> dict[str, str]:
    return {name: str(value) for name, value in values.items()}


type Write = Callable[[TestClient, Connection, Settings], Any]


def post(path: str, **values: object) -> Write:
    """A form on the web"""

    def write(web: TestClient, _db: Connection, _settings: Settings) -> None:
        response = web.post(path, data=form(**values))
        problem = re.search(r'role="alert">.*', response.text)
        assert response.status_code in (200, 303) and not problem, problem

    return write


def send(method: str, path: str, body: object = None) -> Write:
    """One of today's routes"""

    def write(web: TestClient, _db: Connection, _settings: Settings) -> None:
        response = web.request(method, f"{A}/{path}", json=body)
        assert response.is_success, response.text

    return write


def join(web: TestClient, db: Connection, settings: Settings) -> None:
    creator = db.execute(select(users).where(users.c.name == "Nora")).one()
    nora = invites.Creator(User(id=creator.id, name="Nora", is_admin=True))
    link = invites.invite_to_join(db, settings, HOUSEHOLD_ID, nora)
    browser = TestClient(web.app, base_url=HOST, follow_redirects=False)
    device = Authenticator()
    device.origin = HOST
    assert accept(browser, link, "Ben", device=device).status_code == 303


def record_from_the_copy(_web: TestClient, db: Connection, _settings: Settings) -> None:
    store = products._store_copied  # pyright: ignore[reportPrivateUsage]
    store(db, {EGGS_CODE: {"product_name": "Eier", "brands": "Coop"}})


def record_from_the_api(web: TestClient, db: Connection, _settings: Settings) -> None:
    """For something in the inbox, when somebody opens it."""
    record: Json = {"status": 1, "product": {"code": NEW_CODE, "product_name": "Brot"}}
    transport = httpx2.MockTransport(lambda _: httpx2.Response(200, json=record))
    client = openfoodfacts.client
    openfoodfacts.client = openfoodfacts.Client(transport)
    try:
        assert web.get(f"{A}/barcodes/{NEW_CODE}").status_code == 200
    finally:
        openfoodfacts.client = client


def put_in_receipt(web: TestClient, db: Connection, settings: Settings) -> None:
    line, new = uuid4(), uuid4()
    lines = [{"id": line, "kind": "item", "text": "BROT", "amount": 299}]
    receipt = ReceiptCreate.model_validate({"id": uuid4(), "currency": "EUR", "lines": lines})
    demo = User(id=USER_ID, name="Demo", is_admin=False)
    receipt_store.read_receipt(db, HOUSEHOLD_ID, demo, settings, receipt)
    put_in = {
        "line_id": line,
        "event_id": uuid4(),
        "product_id": new,
        "location_id": PANTRY,
        "count": 1,
        "code": "4006381333931",
        "parent_id": OILS,
    }
    with transaction(db):  # Or it would be asked for.
        db.execute(
            insert(source_records).values(
                source="openfoodfacts",
                code="4006381333931",
                payload={"code": "4006381333931", "product_name": "Stift"},
                fetched_at=now(),
            )
        )
    request = ReceiptPutIn.model_validate({"lines": [put_in]})
    receipt_store.put_in(db, HOUSEHOLD_ID, demo, settings, receipt.id, request)


NEW = str(uuid4())
OIL_LOT, JUICE_EVENT = lot_of(1, 0), demo_id("event 8 0")
EDITED_PARENT = {"parent_name": "Oils", "default_location_id": CELLAR}
NEW_PRODUCT = {
    "into": OILS,
    "parent_id": uuid4(),
    "product_id": uuid4(),
    "name": "Mine",
    "items_per_scan": 1,
    "default_location_id": PANTRY,
    "location_id": PANTRY,
    "count": 1,
}
PLACE = {"product_id": str(EGGS_PRODUCT), "location_id": str(PANTRY)}
PARENT = {"name": "Bread", "default_location_id": str(PANTRY), "asks_for_expiry": False}

WRITES: dict[str, tuple[Write, set[str]]] = {
    # The web
    "web add": (
        post(f"/products/{JUICE}/add", id=uuid4(), location_id=PANTRY, count=1),
        {"lot", "event"},
    ),
    "web use": (post(f"/lots/{OIL_LOT}", id=uuid4(), type="use", count=1), {"lot", "event"}),
    "web move": (
        post(f"/lots/{OIL_LOT}", id=uuid4(), type="move", count=1, location_id=FRIDGE),
        {"lot", "event"},
    ),
    "web take a part": (
        post(f"/lots/{OIL_LOT}", id=uuid4(), type="use", part="true", amount=100, unit="ml"),
        {"lot", "event"},
    ),
    "web what is left": (
        post(f"/lots/{OIL_LOT}", id=uuid4(), type="set_left", count=1, left=100, unit="ml"),
        {"lot", "event"},
    ),
    "web undo": (post(f"/events/{JUICE_EVENT}/undo", id=uuid4()), {"lot", "event"}),
    "web new product": (post("/products/new", id=uuid4(), **NEW_PRODUCT), {"product", "event"}),
    "web edit product": (post(f"/products/{OIL}/edit", name="Mine", parent=OILS), {"product"}),
    "web barcode": (
        post(f"/products/{OIL}/barcodes", code="4006381333931", items_per_scan=2),
        {"product"},
    ),
    "web remove barcode": (
        post(f"/products/{EGGS_PRODUCT}/barcodes/{EGGS_CODE}/remove"),
        {"product"},
    ),
    "web edit parent": (post(f"/parents/{OILS}/edit", **EDITED_PARENT), {"parent"}),
    "web merge": (post(f"/parents/{OILS}/merge", into=EGGS), {"parent", "product", "gone"}),
    "web delete": (post(f"/products/{NEW}/delete"), {"product"}),
    "web delete parent": (post(f"/parents/{NEW}/delete", product_count=1), {"product", "parent"}),
    "web sort out": (
        post(f"/inbox/{NEW}", id=uuid4(), items=NEW, **NEW_PRODUCT),
        {"inbox", "product", "event"},
    ),
    "web discard": (post(f"/inbox/{NEW}/discard", items=NEW), {"inbox"}),
    "web scan": (
        post("/scan", id=uuid4(), code=EGGS_CODE, mode="put_in", location_id=PANTRY),
        {"lot", "event"},
    ),
    "settings add": (post("/settings/locations", name="Attic"), {"location"}),
    "settings rename": (post(f"/settings/locations/{PANTRY}", name="Larder"), {"location"}),
    "settings delete": (post(f"/settings/locations/{FRIDGE}/delete"), {"gone"}),
    "own name": (post("/account/name", name="Norah"), {"user"}),
    "join": (join, {"user"}),
    # Today's routes
    "route event": (
        send(
            "POST",
            "events",
            {"type": "use", "id": str(uuid4()), "lot_id": str(OIL_LOT), "count": 1},
        ),
        {"lot", "event"},
    ),
    "route location": (send("POST", "locations", {"id": NEW, "name": "Attic"}), {"location"}),
    "route parent": (send("POST", "parents", {"id": str(uuid4())} | PARENT), {"parent"}),
    "route update parent": (send("PUT", f"parents/{EGGS}", PARENT | {"minimum": None}), {"parent"}),
    "route merge": (
        send("POST", f"parents/{OILS}/merge", {"into_id": str(EGGS)}),
        {"parent", "product", "gone"},
    ),
    "route delete parent": (send("DELETE", f"parents/{NEW}"), {"product", "parent"}),
    "route product": (
        send("POST", "products", {"id": str(uuid4()), "parent_id": str(OILS)}),
        {"product"},
    ),
    "route update product": (
        send("PATCH", f"products/{OIL}", {"edits": {"name": "Mine"}}),
        {"product"},
    ),
    "route delete product": (send("DELETE", f"products/{NEW}"), {"product"}),
    "route barcode": (
        send("POST", f"products/{OIL}/barcodes", {"code": "4006381333931"}),
        {"product"},
    ),
    "route inbox": (
        send("POST", "inbox", {"id": str(uuid4()), "code": EGGS_CODE, "scans": 1}),
        {"inbox"},
    ),
    "route resolve": (
        send("POST", f"inbox/{NEW}/resolve", PLACE | {"event_id": str(uuid4())}),
        {"inbox", "lot", "event"},
    ),
    "route discard": (send("DELETE", f"inbox/{NEW}"), {"inbox"}),
    "receipt": (put_in_receipt, {"product", "record", "lot", "event"}),
    # Open Food Facts
    "copy": (record_from_the_copy, {"product", "record"}),
    "api": (record_from_the_api, {"inbox", "record"}),
}


@pytest.mark.parametrize("name", WRITES)
def test_whatever_writes_reaches_the_phones(
    name: str,
    phone: Phone,
    web: TestClient,
    db: Connection,
    settings: Settings,
) -> None:
    write, tables = WRITES[name]
    # Something without stock to delete, and something in the inbox
    phone.sync()
    product = {"type": "create_product", "product_id": NEW, "parent_id": NEW}
    phone.make({"type": "create_parent", "parent_id": NEW, **PARENT, "name": "Empty"})
    phone.make(product)
    code = EGGS_CODE if name == "route resolve" else NEW_CODE
    phone.make({"type": "add_to_inbox", "item_id": NEW, "code": code, "scans": 1})
    phone.sync()
    assert phone.refused == {}
    before = dict(phone.rows)
    db.rollback()

    write(web, db, settings)
    answer = phone.send()
    assert tables <= {row["table"] for row in answer["rows"]}
    phone.take_over(answer)
    assert phone.rows != before
    assert without_old_records(phone.rows) == in_database(db, HOUSEHOLD_ID)


def test_every_table_is_sent() -> None:
    assert set(SyncTable) == set(rules.TABLES)


# Random phones


ROUNDS = int(os.environ.get("ROUNDS", "6"))
CODES = ("96385074", "4006381333931", "4000000000020", "4000000000037", "3017620422003")
PLACES = ("Pantry", "Cellar", "Attic", "Shed", "Garage")


def some_change(random: Random, home: Household) -> Json | None:
    """Few names, barcodes and items, so that the phones often mean the same."""
    found: dict[str, list[Json]] = {}
    for row in json.loads(home.rows()):
        found.setdefault(row["table"], []).append(row["row"])
    alive = {
        table: [row for row in found.get(table, ()) if not row.get("deleted_at")]
        for table in ("location", "parent", "product", "event")
    }
    alive["lot"] = [lot for lot in found.get("lot", ()) if lot["count"] > 0]
    alive["inbox"] = [
        item
        for item in found.get("inbox", ())
        if item["event_id"] is None and item["discarded_at"] is None
    ]

    def some(table: str) -> str:
        return random.choice(alive[table])["id"]

    kind = random.choices(
        ["add", "use", "discard", "move", "set_expiry", "set_weight", "correct", "undo"]
        + ["set_left"]
        + ["add_to_inbox", "resolve_inbox", "discard_inbox", "create_parent", "edit_parent"]
        + ["delete_parent", "merge_parent", "create_product", "edit_product", "delete_product"]
        + ["set_barcode", "remove_barcode"]
        + ["create_location", "rename_location", "delete_location"],
        [14, 9, 2, 6, 2, 1, 2, 6, 2, 3, 4, 1, 3, 2, 1, 1, 4, 2, 1, 1, 1, 2, 2, 3],
    )[0]
    name = random.choice(["Pasta", "PASTA", "Rice", "Milk", "Eggs"])
    code = random.choice(CODES)
    dates = [None, None, "2027-05-01", "2027-06-01"]
    changed: Json = {}
    try:
        match kind:
            case "add":
                changed = {
                    "product_id": some("product"),
                    "location_id": some("location"),
                    "expires_on": random.choice(dates),
                    "weight": random.choice([None, None, None, 480]),
                    "left": random.choice([None, None, None, {"value": 200, "unit": "g"}]),
                    "count": random.randint(1, 3),
                }
            case "use" | "discard" | "move" | "set_expiry" | "set_weight" | "set_left" | "correct":
                lot = random.choice(alive["lot"])
                names = ("product_id", "location_id", "expires_on", "weight", "left")
                count = random.randint(1, lot["count"])
                changed = {"lot": {name: lot[name] for name in names}, "count": count}
                part = {"value": random.choice([100, 200, 300]), "unit": "g"}
                if kind in ("use", "discard") and random.random() < 0.5:
                    changed |= {"count": 1, "amount": part}
                elif kind == "set_left":
                    changed["left"] = random.choice([None, part])
                elif kind == "move":
                    changed["location_id"] = some("location")
                elif kind == "set_expiry":
                    changed["expires_on"] = random.choice(dates)
                elif kind == "set_weight":
                    changed["weight"] = random.choice([None, 480])
                elif kind == "correct":
                    changed = {"lot": changed["lot"], "delta": random.choice([-count, 2])}
            case "undo":
                changed = {"event_id": some("event")}
            case "add_to_inbox":
                changed = {
                    "item_id": str(uuid4()),
                    "code": code,
                    "scans": 2,
                    "location_id": random.choice([None, some("location")]),
                }
            case "resolve_inbox":
                item = random.choice(alive["inbox"])
                owner = next(
                    product["id"]
                    for product in alive["product"]
                    if any(b["code"] == item["code"] for b in product["barcodes"])
                )
                changed = {
                    "item_id": item["id"],
                    "product_id": owner,
                    "location_id": some("location"),
                }
            case "discard_inbox":
                changed = {"item_id": some("inbox")}
            case "create_parent":
                changed = {
                    "parent_id": str(uuid4()),
                    "name": name,
                    "default_location_id": some("location"),
                    "minimum": random.choice([None, {"value": 2, "unit": "items"}]),
                }
            case "edit_parent":
                changed = {
                    "parent_id": some("parent"),
                    "name": random.choice([None, name]),
                    "asks_for_weight": random.choice([True, False]),
                    "asks_for_amount": random.choice([None, True, False]),
                    "no_minimum": random.choice([True, False]),
                }
            case "delete_parent":
                changed = {"parent_id": some("parent")}
            case "merge_parent":
                changed = {"parent_id": some("parent"), "into_id": some("parent")}
            case "create_product":
                barcode = {"code": code, "items_per_scan": 6}
                changed = {
                    "product_id": str(uuid4()),
                    "parent_id": some("parent"),
                    "barcode": random.choice([None, barcode]),
                    "edits": {"brand": random.choice([None, "Mutti"]), "shape": "tin"},
                }
            case "edit_product":
                look = {"drawing": "tin", "palette": "navy"}
                changed = {
                    "product_id": some("product"),
                    "parent_id": random.choice([None, some("parent")]),
                    "edits": {
                        "shape": random.choice([None, "box"]),
                        "look": random.choice([None, look]),
                    },
                    "clear": random.choice([[], ["brand"]]),
                }
            case "delete_product":
                changed = {"product_id": some("product")}
            case "set_barcode":
                changed = {
                    "product_id": some("product"),
                    "code": code,
                    "items_per_scan": random.randint(1, 2),
                }
            case "create_location":
                changed = {"location_id": str(uuid4()), "name": random.choice(PLACES)}
            case "rename_location":
                changed = {"location_id": some("location"), "name": random.choice(PLACES)}
            case "delete_location":
                changed = {"location_id": some("location")}
            case _:
                changed = {"product_id": some("product"), "code": code}
    except IndexError, StopIteration:
        return None  # There is none of these.
    return {"type": kind, **changed}


def change_on_the_server(random: Random, db: Connection) -> None:
    """What does not come from a phone: the web, the settings, and Open Food Facts."""
    db.rollback()
    home = rules.household(db, HOUSEHOLD_ID)
    places = [row["row"] for row in json.loads(home.rows()) if row["table"] == "location"]
    place = random.choice(places)["id"]
    name = random.choice(PLACES)
    what = random.randrange(6)
    try:
        if what == 0:
            code = random.choice(CODES)
            record = {"code": code, "product_name": f"Name {random.randrange(9)}"}
            products._store_record(db, code, record)  # pyright: ignore[reportPrivateUsage]
        elif what == 1:
            auth.rename_user(db, HOUSEHOLD_ID, USER_ID, f"Demo {random.randrange(9)}")
        elif what == 2:
            new = {"type": "create_location", "location_id": uuid4(), "name": name}
            rules.change(db, HOUSEHOLD_ID, new)
        elif what == 3:
            rules.change(
                db,
                HOUSEHOLD_ID,
                {"type": "rename_location", "location_id": place, "name": name},
            )
        elif what == 4:
            rules.change(db, HOUSEHOLD_ID, {"type": "delete_location", "location_id": place})
        elif content := some_change(random, home):
            rules.change(db, HOUSEHOLD_ID, content, user_id=USER_ID, command_id=uuid4())
    except TinkeeperError, rules.LocationInUse:
        pass


def check_counts(db: Connection) -> None:
    """Each lot is the sum of its changes."""
    db.rollback()
    here = event_changes.c.household_id == HOUSEHOLD_ID
    delta = func.sum(event_changes.c.delta)
    query = select(event_changes.c.lot_id, delta).where(here).group_by(event_changes.c.lot_id)
    sums = {row[0]: row[1] for row in db.execute(query)}
    for row in db.execute(select(lots.c.id, lots.c.count)):
        assert row[1] == sums.pop(row[0], 0)
    assert not sums


@pytest.mark.parametrize("seed", range(ROUNDS))
def test_everybody_ends_up_with_the_same(
    seed: int,
    app: FastAPI,
    settings: Settings,
    db: Connection,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Phones without a connection most of the time, whose answers get lost. The seed is in the
    name of the test. ``ROUNDS=200`` tries more of them."""
    print(f"Seed {seed}")
    random = Random(seed)
    with transaction(db):
        nora = add_user(db, HOUSEHOLD_ID)
        rules.touch(db, HOUSEHOLD_ID)
    # Two of the phones belong to the same person.
    phones = [Phone(app, settings, user_id) for user_id in (USER_ID, USER_ID, nora)]
    for phone in phones[1:]:
        phone.sync()
    happened = Counter[str]()
    monkeypatch.setattr(sync, "ROWS", random.choice([3, 10, 1000]))
    monkeypatch.setattr(sync, "SECONDS", random.choice([0.0, 5.0, 5.0]))
    how_often = random.choice([0.03, 0.1, 0.4])
    shown: dict[UUID, Household] = {}

    for _ in range(200):
        if random.random() < 0.05:
            kept.clear()
        if random.random() < 0.08:
            change_on_the_server(random, db)
            continue
        phone = random.choice(phones)
        if not phone.is_complete or random.random() < how_often:
            answer = phone.send(random.randint(0, 100))
            if random.random() < 0.25:
                happened["lost"] += 1
                continue
            happened["refused"] += sum(r["refusal"] is not None for r in answer["results"])
            phone.take_over(answer)
            shown.pop(phone.id, None)
            continue
        home = shown.get(phone.id) or phone.shown()
        if content := some_change(random, home):
            minutes = timedelta(minutes=random.randint(-200, 200))
            command: Json = {
                "id": str(uuid4()),
                "made_at": (now() + minutes).isoformat(),
                "seen": phone.number,
                "content": content,
            }
            home, result = phone.replay(home, command)
            # What somebody does is possible from what they see.
            if result["refusal"] is None:
                phone.queue.append(command)
                happened["made"] += 1
            shown[phone.id] = home

    for phone in phones:
        phone.sync()
    check_counts(db)
    everything = in_database(db, HOUSEHOLD_ID)
    for phone in phones:
        phone.sync()
        assert without_old_records(phone.rows) == everything
        assert phone.position == phones[0].position
    assert happened["made"] > 20
    happened["short"] = sum(row["row"].get("short", 0) > 0 for row in everything.values())
    print(dict(happened))


def test_expiry(phone: Phone) -> None:
    """Dates are the same in both directions."""
    day = (TODAY + timedelta(days=9)).isoformat()
    phone.sync()
    phone.make(add() | {"expires_on": day, "weight": 480})
    phone.sync()
    (lot,) = [
        row["row"]
        for k, row in phone.rows.items()
        if k[0] == "lot" and row["row"]["weight"] == 480 and row["row"]["product_id"] == str(JUICE)
    ]
    assert date.fromisoformat(lot["expires_on"]) == date.fromisoformat(day)

"""Nobody can see or change anything of another household."""

import json
from collections.abc import Callable
from datetime import timedelta
from pathlib import Path
from typing import Any
from uuid import UUID, uuid4

import pytest
from conftest import TODAY, lot_of
from fastapi import FastAPI
from fastapi.routing import APIRoute
from fastapi.testclient import TestClient
from household_guard import FindsDeleted, Unscoped, check
from sqlalchemy import Connection, delete, func, insert, or_, select, update
from sqlalchemy.exc import IntegrityError

from tinkeeper import auth, demo, kept, rules, schema, stock
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import transaction
from tinkeeper.demo import CELLAR, HOUSEHOLD_ID, PANTRY, USER_ID, demo_id
from tinkeeper.households import create_household
from tinkeeper.routes import account, api, changes, scan, server, signin, web
from tinkeeper.routes import inbox as inbox_pages
from tinkeeper.routes import products as product_pages
from tinkeeper.schema import (
    ALL_HOUSEHOLDS,
    WITH_DELETED,
    event_changes,
    events,
    ever_in_household,
    in_household,
    inbox,
    lots,
    parents,
    products,
    users,
)

SAME_SITE = {"Sec-Fetch-Site": "same-origin"}
HERE = uuid4()

EGGS, TOMATOES = demo_id("Eggs"), demo_id("Canned tomatoes")
EGGS_PRODUCT = demo_id("Coop Free-range eggs")
EGGS_CODE = "4000000000082"
WAITING = demo_id("waiting")


type Contents = dict[str, list[tuple[Any, ...]]]


def contents(db: Connection, household_id: UUID) -> Contents:
    db.rollback()
    return {
        table.name: sorted(map(tuple, db.execute(statement).all()), key=repr)
        for table in schema.metadata.sorted_tables
        if "household_id" in table.c
        for statement in [select(table).where(ever_in_household(table, household_id))]
    }


def add_user(db: Connection, household_id: UUID) -> UUID:
    user_id = uuid4()
    db.execute(
        insert(users).values(
            id=user_id,
            household_id=household_id,
            name="Nora",
            is_admin=True,
            is_server_admin=False,
            created_at=now(),
        )
    )
    return user_id


def signed_in(app: FastAPI, db: Connection, settings: Settings, user_id: UUID) -> TestClient:
    """In the app and on the web."""
    with transaction(db):
        app_token, _ = auth.create_session(db, user_id, "app", settings.app_session_lifetime)
    web_token = auth.start_web_session(db, user_id, settings.web_session_lifetime)
    client = TestClient(
        app, headers={"Authorization": f"Bearer {app_token}"} | SAME_SITE, follow_redirects=False
    )
    client.cookies.set(auth.SESSION_COOKIE, web_token)
    return client


@pytest.fixture
def settings(tmp_path: Path) -> Settings:
    return Settings(data_dir=tmp_path, dev_login=True, public_url="http://localhost:8377")


@pytest.fixture
def waiting(client: TestClient) -> None:
    """An item in the inbox of the demo household."""
    body = {"id": str(WAITING), "code": EGGS_CODE, "scans": 1, "location_id": str(PANTRY)}
    assert client.post("/api/v1/inbox", json=body).status_code == 200


RECEIPT = demo_id("receipt")
LINE = demo_id("receipt line")


def receipt_of(receipt_id: UUID | str, line_id: UUID | str) -> dict[str, Any]:
    line = {"id": str(line_id), "kind": "item", "text": "COOP EIER", "amount": 329}
    return {"id": str(receipt_id), "currency": "EUR", "lines": [line]}


@pytest.fixture
def receipt_read(client: TestClient) -> None:
    """A receipt of the demo household."""
    assert client.post("/api/v1/receipts", json=receipt_of(RECEIPT, LINE)).status_code == 200


@pytest.fixture
def invited(db: Connection) -> None:
    """A link to join the demo household."""
    with transaction(db):
        db.execute(
            insert(schema.invites).values(
                id=INVITE,
                token_hash="x",
                kind="join",
                household_id=HOUSEHOLD_ID,
                created_at=now(),
                expires_at=now() + timedelta(days=1),
            )
        )


# Unknown ids: what belongs to another household is treated like something that does not exist


class Neighbour:
    """Someone in another household, with a few things of their own."""

    def __init__(self, client: TestClient, household_id: UUID) -> None:
        self.client = client
        self.household_id = household_id
        self.location = client.get("/api/v1/stock").json()["locations"][0]["id"]
        self.parent, self.product = str(uuid4()), str(uuid4())
        self.post("parents", {"id": self.parent, "name": "Bread"} | self.parent_values)
        barcode = {"code": EGGS_CODE}
        self.post("products", {"id": self.product, "parent_id": self.parent, "barcode": barcode})
        added = self.post("events", self.event("add", product_id=self.product, count=2))
        self.lot = added["lots"][0]["id"]
        self.waiting = str(uuid4())
        self.post("inbox", {"id": self.waiting, "code": EGGS_CODE, "scans": 1})
        self.receipt, self.line = str(uuid4()), str(uuid4())
        self.post("receipts", receipt_of(self.receipt, self.line))

    @property
    def parent_values(self) -> dict[str, Any]:
        return {
            "default_location_id": self.location,
            "asks_for_expiry": False,
            "minimum": None,
        }

    def event(self, kind: str, **values: object) -> dict[str, Any]:
        values = {"location_id": self.location} | values if kind == "add" else values
        return {"type": kind, "id": str(uuid4())} | values

    def put_in(self, **values: object) -> dict[str, Any]:
        line = {
            "line_id": self.line,
            "event_id": str(uuid4()),
            "product_id": self.product,
            "location_id": self.location,
            "count": 1,
        }
        return {"lines": [line | values]}

    def form(self, **values: str) -> dict[str, str]:
        """For a page that changes the stock."""
        return {"id": str(uuid4()), "count": "1"} | values

    def new_product(self, **values: str) -> dict[str, str]:
        """For the pages that create a product and put it in."""
        ids = {"parent_id": str(uuid4()), "product_id": str(uuid4())}
        details = {"into": "new", "name": "Mine", "items_per_scan": "1"}
        return self.form(default_location_id=self.location) | ids | details | values

    def parent_form(self, location: str | None = None) -> dict[str, str]:
        return {"parent_name": "Mine", "default_location_id": location or self.location}

    def post(self, path: str, body: dict[str, Any]) -> dict[str, Any]:
        response = self.client.post(f"/api/v1/{path}", json=body)
        assert response.status_code == 200, response.text
        return response.json()


@pytest.fixture
def neighbour(app: FastAPI, db: Connection, settings: Settings) -> Neighbour:
    with transaction(db):
        household_id = create_household(db, "Next door")
        user_id = add_user(db, household_id)
    return Neighbour(signed_in(app, db, settings, user_id), household_id)


type Case = tuple[str, str, object, Callable[[Neighbour, str], Any]]
"""Method, route, the id in the other household, and the body or form for an id."""

LOT = lot_of(8, 0)
EVENT = demo_id("event 8 0")
INVITE = demo_id("invite")


def nothing(_neighbour: Neighbour, _id: str) -> None:
    return None


A = "/api/v1"
CASES: list[Case] = [
    ("GET", A + "/parents/{id}", EGGS, nothing),
    ("PUT", A + "/parents/{id}", EGGS, lambda n, i: {"name": "Mine"} | n.parent_values),
    (
        "PUT",
        A + "/parents/{own_parent}",
        PANTRY,
        lambda n, i: n.parent_values | {"name": "Mine", "default_location_id": i},
    ),
    ("DELETE", A + "/parents/{id}", EGGS, nothing),
    ("POST", A + "/parents/{id}/merge", EGGS, lambda n, i: {"into_id": n.parent}),
    ("POST", A + "/parents/{own_parent}/merge", EGGS, lambda n, i: {"into_id": i}),
    (
        "POST",
        A + "/parents",
        PANTRY,
        lambda n, i: (
            n.parent_values | {"id": str(uuid4()), "name": "Mine", "default_location_id": i}
        ),
    ),
    ("POST", A + "/products", EGGS, lambda n, i: {"id": str(uuid4()), "parent_id": i}),
    ("PATCH", A + "/products/{id}", EGGS_PRODUCT, lambda n, i: {"edits": {"name": "Mine"}}),
    ("DELETE", A + "/products/{id}", EGGS_PRODUCT, nothing),
    ("PATCH", A + "/products/{own_product}", EGGS, lambda n, i: {"parent_id": i}),
    ("POST", A + "/products/{id}/barcodes", EGGS_PRODUCT, lambda n, i: {"code": "96385074"}),
    ("POST", A + "/events", EGGS_PRODUCT, lambda n, i: n.event("add", product_id=i, count=1)),
    (
        "POST",
        A + "/events",
        PANTRY,
        lambda n, i: n.event("add", product_id=n.product, location_id=i, count=1),
    ),
    ("POST", A + "/events", LOT, lambda n, i: n.event("use", lot_id=i, count=1)),
    ("POST", A + "/events", LOT, lambda n, i: n.event("discard", lot_id=i, count=1)),
    ("POST", A + "/events", LOT, lambda n, i: n.event("correct", lot_id=i, delta=1)),
    ("POST", A + "/events", LOT, lambda n, i: n.event("set_expiry", lot_id=i, count=1)),
    ("POST", A + "/events", LOT, lambda n, i: n.event("set_weight", lot_id=i, weight=5, count=1)),
    ("POST", A + "/events", LOT, lambda n, i: n.event("set_left", lot_id=i, count=1)),
    (
        "POST",
        A + "/events",
        LOT,
        lambda n, i: n.event("move", lot_id=i, location_id=n.location, count=1),
    ),
    (
        "POST",
        A + "/events",
        CELLAR,
        lambda n, i: n.event("move", lot_id=n.lot, location_id=i, count=1),
    ),
    ("POST", A + "/events", EVENT, lambda n, i: n.event("undo", event_id=i)),
    ("GET", A + "/events?before={id}", EVENT, nothing),
    (
        "POST",
        A + "/inbox",
        PANTRY,
        lambda n, i: {"id": str(uuid4()), "code": EGGS_CODE, "scans": 1, "location_id": i},
    ),
    (
        "POST",
        A + "/inbox/{id}/resolve",
        WAITING,
        lambda n, i: {
            "event_id": str(uuid4()),
            "product_id": n.product,
            "location_id": n.location,
        },
    ),
    (
        "POST",
        A + "/inbox/{own_waiting}/resolve",
        EGGS_PRODUCT,
        lambda n, i: {"event_id": str(uuid4()), "product_id": i, "location_id": n.location},
    ),
    (
        "POST",
        A + "/inbox/{own_waiting}/resolve",
        PANTRY,
        lambda n, i: {"event_id": str(uuid4()), "product_id": n.product, "location_id": i},
    ),
    ("DELETE", A + "/inbox/{id}", WAITING, nothing),
    (
        "POST",
        A + "/events",
        LINE,
        lambda n, i: n.event("add", product_id=n.product, count=1, receipt_line_id=i),
    ),
    ("GET", A + "/receipts/{id}", RECEIPT, nothing),
    ("POST", A + "/receipts/{id}/put-in", RECEIPT, lambda n, i: n.put_in()),
    ("POST", A + "/receipts/{own_receipt}/put-in", LINE, lambda n, i: n.put_in(line_id=i)),
    (
        "POST",
        A + "/receipts/{own_receipt}/put-in",
        EGGS_PRODUCT,
        lambda n, i: n.put_in(product_id=i),
    ),
    ("POST", A + "/receipts/{own_receipt}/put-in", PANTRY, lambda n, i: n.put_in(location_id=i)),
    (
        "POST",
        A + "/receipts/{own_receipt}/put-in",
        EGGS,
        lambda n, i: n.put_in(product_id=str(uuid4()), code="96385074", parent_id=i),
    ),
    ("POST", A + "/receipts/{id}/lines/{own_line}/not-food", RECEIPT, nothing),
    ("POST", A + "/receipts/{own_receipt}/lines/{id}/not-food", LINE, nothing),
    ("DELETE", A + "/receipts/{id}/lines/{own_line}/not-food", RECEIPT, nothing),
    ("DELETE", A + "/receipts/{own_receipt}/lines/{id}/not-food", LINE, nothing),
    ("GET", "/parents/{id}", EGGS, nothing),
    ("GET", "/products/{id}/add", EGGS_PRODUCT, nothing),
    ("POST", "/products/{id}/add", EGGS_PRODUCT, lambda n, i: n.form(location_id=n.location)),
    ("POST", "/products/{own_product}/add", PANTRY, lambda n, i: n.form(location_id=i)),
    ("GET", "/lots/{id}", LOT, nothing),
    ("POST", "/lots/{id}", LOT, lambda n, i: n.form(type="use")),
    ("POST", "/lots/{id}", LOT, lambda n, i: n.form(type="move", location_id=n.location)),
    ("POST", "/lots/{own_lot}", CELLAR, lambda n, i: n.form(type="move", location_id=i)),
    ("POST", "/events/{id}/undo", EVENT, lambda n, i: n.form()),
    # routes/products.py
    ("POST", "/products/delete", EGGS, lambda n, i: {"parent": i}),
    ("POST", "/products/delete", EGGS_PRODUCT, lambda n, i: {"product": i}),
    ("POST", "/products/delete/confirmed", EGGS, lambda n, i: {"parent": i, "product_count": "1"}),
    ("POST", "/products/delete/confirmed", EGGS_PRODUCT, lambda n, i: {"product": i}),
    ("GET", "/parents/{id}/edit", EGGS, nothing),
    ("POST", "/parents/{id}/edit", EGGS, lambda n, i: n.parent_form()),
    ("POST", "/parents/{own_parent}/edit", PANTRY, lambda n, i: n.parent_form(i)),
    ("GET", "/parents/{id}/merge", EGGS, nothing),
    ("GET", "/parents/{own_parent}/merge?into={id}", EGGS, nothing),
    ("GET", "/parents/{id}/merge?into={own_parent}", EGGS, nothing),
    ("POST", "/parents/{id}/merge", EGGS, lambda n, i: {"into": n.parent}),
    ("POST", "/parents/{own_parent}/merge", EGGS, lambda n, i: {"into": i}),
    ("GET", "/parents/{id}/delete", EGGS, nothing),
    ("POST", "/parents/{id}/delete", EGGS, lambda n, i: {"product_count": "1"}),
    ("GET", "/products/{id}/edit", EGGS_PRODUCT, nothing),
    ("POST", "/products/{id}/edit", EGGS_PRODUCT, lambda n, i: {"name": "Mine"}),
    ("POST", "/products/{own_product}/edit", EGGS, lambda n, i: {"name": "Mine", "parent": i}),
    (
        "POST",
        "/products/{id}/barcodes",
        EGGS_PRODUCT,
        lambda n, i: {"code": "96385074", "items_per_scan": "1"},
    ),
    ("GET", "/products/{id}/barcodes/" + EGGS_CODE + "/remove", EGGS_PRODUCT, nothing),
    ("POST", "/products/{id}/barcodes/" + EGGS_CODE + "/remove", EGGS_PRODUCT, nothing),
    ("GET", "/products/{id}/delete", EGGS_PRODUCT, nothing),
    ("POST", "/products/{id}/delete", EGGS_PRODUCT, nothing),
    # routes/inbox.py
    ("GET", "/products/new?parent={id}", EGGS, nothing),
    ("POST", "/products/new", EGGS, lambda n, i: n.new_product(into=i)),
    ("POST", "/products/new", PANTRY, lambda n, i: n.new_product(location_id=i)),
    ("POST", "/products/new", PANTRY, lambda n, i: n.new_product(default_location_id=i)),
    ("GET", "/inbox/{id}", WAITING, nothing),
    ("POST", "/inbox/{id}", WAITING, lambda n, i: n.new_product(into=n.product)),
    ("POST", "/inbox/{own_waiting}", EGGS, lambda n, i: n.new_product(into=i)),
    ("POST", "/inbox/{own_waiting}", EGGS_PRODUCT, lambda n, i: n.new_product(into=i)),
    (
        "POST",
        "/inbox/{own_waiting}",
        PANTRY,
        lambda n, i: n.new_product(into=n.product, location_id=i),
    ),
    (
        "POST",
        "/inbox/{own_waiting}",
        WAITING,
        lambda n, i: n.new_product(into=n.product, items=i),
    ),
    ("GET", "/inbox/{id}/discard", WAITING, nothing),
    ("POST", "/inbox/{id}/discard", WAITING, nothing),
    ("POST", "/inbox/{own_waiting}/discard", WAITING, lambda n, i: {"items": i}),
    ("GET", "/?location={id}", PANTRY, nothing),
    ("GET", "/history?before={id}", EVENT, nothing),
    (
        "POST",
        "/scan",
        LOT,
        lambda n, i: n.form(code=EGGS_CODE, mode="take_out", lot_id=i),
    ),
    ("POST", "/scan/{id}/undo", EVENT, nothing),
    ("POST", "/scan/{id}/undo", WAITING, nothing),
    ("POST", "/scan/{id}/expiry", EVENT, lambda n, i: {"expires_on": "2027-05-01"}),
    ("POST", "/settings/locations/{id}", PANTRY, lambda n, i: {"name": "Mine"}),
    ("POST", "/settings/locations/{id}/delete", CELLAR, nothing),
    ("POST", "/settings/users/{id}/end-sessions", USER_ID, nothing),
    ("POST", "/settings/users/{id}/role", USER_ID, lambda n, i: {"is_admin": "true"}),
    ("GET", "/settings/users/{id}/remove", USER_ID, nothing),
    ("POST", "/settings/users/{id}/remove", USER_ID, nothing),
    ("POST", "/settings/users/{id}/recover", USER_ID, nothing),
    ("POST", "/settings/invites/{id}/delete", INVITE, nothing),
]

WITHOUT_IDS = {
    ("POST", A + "/session"),
    ("DELETE", A + "/session"),
    ("GET", A + "/me"),
    ("GET", A + "/stock"),
    ("GET", A + "/parents"),
    ("GET", A + "/products"),
    ("GET", A + "/inbox"),
    ("POST", A + "/receipts"),
    ("GET", A + "/receipts"),
    ("POST", A + "/locations"),
    # The ids are in the commands, see test_commands_about_things_of_others
    ("POST", A + "/sync"),
    # Barcodes and pictures are the same for everyone, see test_barcodes_of_other_households
    ("GET", A + "/barcodes/{}"),
    ("GET", A + "/pictures/{}"),
    # Web pages: routes/products.py
    ("GET", "/products"),
    # Web pages: routes/inbox.py
    ("GET", "/put-in"),
    ("GET", "/inbox"),
    # Web pages: routes/scan.py
    ("GET", "/scan"),
    ("GET", "/login"),
    ("POST", "/login"),
    ("GET", "/confirm"),
    ("POST", "/confirm"),
    ("POST", "/logout"),
    ("GET", "/settings"),
    # The same for everyone, see test_no_connection
    ("GET", "/offline"),
    ("GET", "/service-worker.js"),
    ("POST", "/settings/locations"),
    ("POST", "/settings/name"),
    # The ids in a file are replaced, see test_transfer.py
    ("GET", "/settings/export"),
    ("POST", "/settings/import"),
    ("POST", "/settings/invites"),
    ("POST", "/login/passkey"),
    ("GET", "/invite"),
    ("GET", "/welcome"),
    ("GET", "/account"),
    ("POST", "/account/name"),
    ("POST", "/account/passkeys"),
    # Tested with those of someone else in test_passkeys.py
    ("POST", "/invite"),
    ("POST", "/invite/accept"),
    ("POST", "/account/passkeys/{}/delete"),
    ("POST", "/account/sessions/{}/end"),
    # For the administrator of the server, who may name any household
    ("GET", "/server"),
    ("POST", "/server/invites"),
    ("POST", "/server/invites/{}/delete"),
    ("GET", "/server/households/{}"),
    ("POST", "/server/households/{}/users/{}/recover"),
    ("POST", "/server/households/{}/delete"),
    ("POST", "/server/open-food-facts/update"),
}
"""Routes that take no id of anything in a household."""


def without_names(path: str) -> str:
    parts = path.split("?")[0].split("/")
    return "/".join("{}" if part.startswith("{") or part.isdigit() else part for part in parts)


def test_every_route_is_considered() -> None:
    routes = {
        (method, without_names(route.path))
        for part in (
            api,
            signin,
            web,
            changes,
            product_pages,
            inbox_pages,
            scan,
            account,
            server,
        )
        for route in part.router.routes
        if isinstance(route, APIRoute) and route.path.strip("/") not in web.ICON_TYPES
        for method in route.methods or ()
    }
    tested = {(method, without_names(path)) for method, path, _, _ in CASES}
    assert not tested & WITHOUT_IDS
    assert tested | WITHOUT_IDS == routes, "Add new routes to CASES or WITHOUT_IDS"


@pytest.mark.usefixtures("waiting", "invited", "receipt_read")
@pytest.mark.parametrize("case", CASES, ids=lambda case: f"{case[0]} {case[1]} {case[2]}")
def test_things_of_others_do_not_exist(case: Case, neighbour: Neighbour, db: Connection) -> None:
    method, path, other_id, body_for = case

    def send(some_id: str) -> tuple[int, str]:
        own = {
            f"own_{n}": getattr(neighbour, n)
            for n in ("parent", "product", "waiting", "lot", "receipt", "line")
        }
        url = path.format(id=some_id, **own)
        kind = "json" if url.startswith(A) else "data"
        response = neighbour.client.request(method, url, **{kind: body_for(neighbour, some_id)})
        return response.status_code, response.text

    theirs, ours = contents(db, HOUSEHOLD_ID), contents(db, neighbour.household_id)
    assert repr(other_id) in repr(theirs)
    answer = send(str(other_id))
    assert answer == send(str(uuid4()))
    # Merging what is gone already does nothing
    if method != "POST" or not path.endswith("/{id}/merge"):
        assert answer[0] == 404
    assert contents(db, HOUSEHOLD_ID) == theirs
    assert contents(db, neighbour.household_id) == ours


type Command = Callable[[Neighbour, str], dict[str, Any]]


def lot_ref(product_id: str, location_id: str) -> dict[str, str]:
    return {"product_id": product_id, "location_id": location_id}


COMMANDS: list[tuple[str, object, Command]] = [
    ("add", EGGS_PRODUCT, lambda n, i: lot_ref(i, n.location) | {"count": 1}),
    ("add", PANTRY, lambda n, i: lot_ref(n.product, i) | {"count": 1}),
    (
        "add",
        LINE,
        lambda n, i: lot_ref(n.product, n.location) | {"count": 1, "receipt_line_id": i},
    ),
    ("use", EGGS_PRODUCT, lambda n, i: {"lot": lot_ref(i, str(PANTRY)), "count": 1}),
    ("discard", EGGS_PRODUCT, lambda n, i: {"lot": lot_ref(i, str(PANTRY)), "count": 1}),
    ("correct", EGGS_PRODUCT, lambda n, i: {"lot": lot_ref(i, str(PANTRY)), "delta": 1}),
    ("set_expiry", EGGS_PRODUCT, lambda n, i: {"lot": lot_ref(i, str(PANTRY)), "count": 1}),
    ("set_weight", EGGS_PRODUCT, lambda n, i: {"lot": lot_ref(i, str(PANTRY)), "count": 1}),
    ("set_left", EGGS_PRODUCT, lambda n, i: {"lot": lot_ref(i, str(PANTRY)), "count": 1}),
    (
        "move",
        EGGS_PRODUCT,
        lambda n, i: {"lot": lot_ref(i, n.location), "count": 1, "location_id": n.location},
    ),
    (
        "move",
        CELLAR,
        lambda n, i: {"lot": lot_ref(n.product, n.location), "count": 1, "location_id": i},
    ),
    ("undo", EVENT, lambda n, i: {"event_id": i}),
    (
        "add_to_inbox",
        PANTRY,
        lambda n, i: {
            "item_id": str(uuid4()),
            "code": EGGS_CODE,
            "scans": 1,
            "location_id": i,
        },
    ),
    ("resolve_inbox", WAITING, lambda n, i: lot_ref(n.product, n.location) | {"item_id": i}),
    (
        "resolve_inbox",
        EGGS_PRODUCT,
        lambda n, i: lot_ref(i, n.location) | {"item_id": n.waiting},
    ),
    ("resolve_inbox", PANTRY, lambda n, i: lot_ref(n.product, i) | {"item_id": n.waiting}),
    (
        "resolve_inbox",
        LINE,
        lambda n, i: lot_ref(n.product, n.location) | {"item_id": n.waiting, "receipt_line_id": i},
    ),
    ("discard_inbox", WAITING, lambda n, i: {"item_id": i}),
    (
        "create_parent",
        PANTRY,
        lambda n, i: {"parent_id": str(uuid4()), "name": "Mine", "default_location_id": i},
    ),
    ("edit_parent", EGGS, lambda n, i: {"parent_id": i, "name": "Mine"}),
    ("edit_parent", PANTRY, lambda n, i: {"parent_id": n.parent, "default_location_id": i}),
    ("delete_parent", EGGS, lambda n, i: {"parent_id": i}),
    ("merge_parent", EGGS, lambda n, i: {"parent_id": n.parent, "into_id": i}),
    ("create_product", EGGS, lambda n, i: {"product_id": str(uuid4()), "parent_id": i}),
    ("edit_product", EGGS_PRODUCT, lambda n, i: {"product_id": i, "edits": {"name": "Mine"}}),
    ("edit_product", EGGS, lambda n, i: {"product_id": n.product, "parent_id": i}),
    ("delete_product", EGGS_PRODUCT, lambda n, i: {"product_id": i}),
    (
        "set_barcode",
        EGGS_PRODUCT,
        lambda n, i: {"product_id": i, "code": "96385074", "items_per_scan": 1},
    ),
    ("remove_barcode", EGGS_PRODUCT, lambda n, i: {"product_id": i, "code": EGGS_CODE}),
]


def sync(client: TestClient, content: dict[str, Any], **more: Any) -> dict[str, Any]:
    command = {"id": str(uuid4()), "made_at": now().isoformat(), "content": content}
    response = client.post(f"{A}/sync", json={"commands": [command]} | more)
    assert response.status_code == 200, response.text
    return response.json()


@pytest.mark.usefixtures("waiting", "receipt_read")
@pytest.mark.parametrize("case", COMMANDS, ids=lambda case: f"{case[0]} {case[1]}")
def test_commands_about_things_of_others(
    case: tuple[str, object, Command], neighbour: Neighbour, db: Connection
) -> None:
    kind, other_id, content_for = case

    def send(some_id: str) -> dict[str, Any]:
        content = {"type": kind} | content_for(neighbour, some_id)
        answer = sync(neighbour.client, content)
        assert some_id not in str(answer["rows"])
        return answer["results"][0]["refusal"]

    def ours() -> Contents:
        found = contents(db, neighbour.household_id)
        # The refusals
        return {name: rows for name, rows in found.items() if name != "commands"}

    theirs, before = contents(db, HOUSEHOLD_ID), ours()
    assert repr(other_id) in repr(theirs)
    refusal = send(str(other_id))
    assert refusal == send(str(uuid4()))
    assert refusal["code"] == "not_found"
    assert contents(db, HOUSEHOLD_ID) == theirs
    assert ours() == before


def test_every_command_is_considered() -> None:
    examples = Path(__file__).parents[2] / "rules" / "tests" / "commands.json"
    known = {command["content"]["type"] for command in json.loads(examples.read_text("utf-8"))}
    # Refused for everyone, see test_answers.py
    of_locations = {"create_location", "rename_location", "delete_location"}
    assert {kind for kind, _, _ in COMMANDS} == known - of_locations


def test_syncing_only_brings_ones_own(
    neighbour: Neighbour, client: TestClient, db: Connection
) -> None:
    """Also with an id or a position of the others."""
    new = {"type": "create_parent", "name": "Wine", "default_location_id": neighbour.location}
    answer = sync(neighbour.client, new | {"parent_id": str(EGGS)})
    assert answer["results"][0]["refusal"] is None
    sync(client, {"type": "edit_parent", "parent_id": str(EGGS), "asks_for_weight": True})
    position = client.post(f"{A}/sync", json={}).json()["position"]
    assert position["id"]
    answer = neighbour.client.post(f"{A}/sync", json={"position": position}).json()
    assert answer["starts_over"]
    ids = {row["row"].get("id") for row in answer["rows"]}
    theirs = {str(row.id) for row in db.execute(select(products.c.id, products.c.household_id))}
    assert ids & theirs == {neighbour.product}
    parent = [row["row"] for row in answer["rows"] if row["row"].get("id") == str(EGGS)]
    assert [row["name"] for row in parent] == ["Wine"]


# The same ids: they can be used in every household, without any effect on the others


def test_same_ids_in_two_households(
    app: FastAPI, client: TestClient, db: Connection, settings: Settings
) -> None:
    household_id, user_id = uuid4(), uuid4()
    with transaction(db):
        demo.fill(db, TODAY, household_id, user_id)
        db.execute(update(users).where(users.c.id == user_id).values(is_admin=True))
    twin = signed_in(app, db, settings, user_id)
    before = contents(db, HOUSEHOLD_ID)
    everything = client.get("/api/v1/stock").json()

    def send(method: str, path: str, body: object = None) -> Any:
        response = twin.request(method, f"/api/v1/{path}", json=body)
        assert response.is_success, response.text
        return response.json() if response.content else None

    def event(kind: str, **values: object) -> dict[str, Any]:
        return {"type": kind, "id": str(uuid4())} | {
            key: value if isinstance(value, int | dict) else str(value)
            for key, value in values.items()
        }

    assert send("GET", "stock") == everything
    send(
        "PUT",
        f"parents/{EGGS}",
        {
            "name": "Mine",
            "default_location_id": str(CELLAR),
            "asks_for_expiry": False,
            "minimum": None,
        },
    )
    send("PATCH", f"products/{EGGS_PRODUCT}", {"edits": {"name": "Mine"}, "clear": ["brand"]})
    send("POST", f"products/{EGGS_PRODUCT}/barcodes", {"code": EGGS_CODE, "items_per_scan": 6})
    assert send("GET", f"barcodes/{EGGS_CODE}")["items_per_scan"] == 6
    use = event("use", lot_id=LOT, count=1)
    assert send("POST", "events", use)["replayed"] is False
    assert send("POST", "events", use)["replayed"] is True
    send("POST", "events", event("undo", event_id=use["id"]))
    send("POST", "events", event("correct", lot_id=LOT, delta=5))
    send("POST", "events", event("move", lot_id=LOT, location_id=CELLAR, count=2))
    send("POST", "events", event("set_weight", lot_id=LOT, weight=300, count=1))
    part = {"value": 100, "unit": "g"}
    send("POST", "events", event("use", lot_id=LOT, count=1, amount=part))
    send("POST", "events", event("set_left", lot_id=LOT, count=1, left=part))
    send("POST", "events", event("undo", event_id=demo_id("event 7 0")))
    waiting = {"id": str(WAITING), "code": EGGS_CODE, "scans": 1}
    send("POST", "inbox", waiting)
    place = {"product_id": str(EGGS_PRODUCT), "location_id": str(PANTRY)}
    send("POST", f"inbox/{WAITING}/resolve", {"event_id": str(uuid4())} | place)
    send("POST", "inbox", waiting | {"id": str(uuid4())})
    send("DELETE", f"inbox/{send('GET', 'inbox')[0]['id']}")
    send("POST", f"parents/{EGGS}/merge", {"into_id": str(TOMATOES)})
    oil = demo_id("Olive oil")
    send("POST", "events", event("use", lot_id=lot_of(1, 0), count=1))
    for _ in range(2):
        send("DELETE", f"products/{demo_id('Monini Classico')}")
        send("DELETE", f"parents/{oil}")
    assert str(oil) not in {entry["parent"]["id"] for entry in send("GET", "products")["parents"]}
    for path, data in (
        (f"/settings/locations/{PANTRY}", {"name": "Larder"}),
        (f"/settings/locations/{demo.FRIDGE}/delete", None),
        (f"/settings/users/{user_id}/end-sessions", None),
    ):
        assert twin.post(path, data=data).status_code == 303

    assert contents(db, HOUSEHOLD_ID) == before
    assert client.get("/api/v1/stock").json() == everything
    # The inbox was used with an id that is still free here.
    assert client.post("/api/v1/inbox", json=waiting).status_code == 200


def test_ids_of_others_are_free(neighbour: Neighbour, db: Connection) -> None:
    before = contents(db, HOUSEHOLD_ID)
    neighbour.post("locations", {"id": str(PANTRY), "name": "Shed"})
    neighbour.post("parents", {"id": str(EGGS), "name": "Wine"} | neighbour.parent_values)
    neighbour.post("products", {"id": str(EGGS_PRODUCT), "parent_id": str(EGGS)})
    add = neighbour.event("add", product_id=str(EGGS_PRODUCT), count=1) | {"id": str(EVENT)}
    assert neighbour.post("events", add)["replayed"] is False
    assert contents(db, HOUSEHOLD_ID) == before


# Nothing shows up in lists


@pytest.mark.usefixtures("waiting")
def test_new_household_is_empty(app: FastAPI, db: Connection, settings: Settings) -> None:
    with transaction(db):
        user_id = add_user(db, create_household(db, "Empty"))
    client = signed_in(app, db, settings, user_id)
    everything = client.get("/api/v1/stock").json()
    assert [place["name"] for place in everything.pop("locations")] == [
        "Cellar",
        "Freezer",
        "Fridge",
        "Pantry",
    ]
    assert everything == {"parents": [], "use_soon": [], "inbox_count": 0}
    assert client.get("/api/v1/parents").json() == []
    assert client.get("/api/v1/parents", params={"query": "e"}).json() == []
    assert client.get("/api/v1/products").json() == {"parents": []}
    assert client.get("/api/v1/events").json() == {"events": [], "next_before": None}
    assert client.get("/api/v1/inbox").json() == []
    names = ["Demo", *(product.parent for product in demo.PRODUCTS)]
    for path in ("/", "/?q=e", "/?low=true", "/put-in?q=e", "/inbox", "/history", "/settings"):
        page = client.get(path)
        assert page.status_code == 200
        assert not [name for name in names if name in page.text], path


def test_barcodes_of_other_households(neighbour: Neighbour, client: TestClient) -> None:
    """Everybody has their own product for a barcode, and suggestions only name own parents."""
    path = f"{A}/barcodes/{EGGS_CODE}"
    assert neighbour.client.get(path).json()["product"]["id"] == neighbour.product
    assert client.get(path).json()["product"]["id"] == str(EGGS_PRODUCT)


def test_the_database_refuses_links_between_households(
    neighbour: Neighbour, db: Connection
) -> None:
    here = neighbour.household_id
    for statement in (
        insert(products).values(household_id=here, id=uuid4(), parent_id=EGGS, created_at=now()),
        insert(lots).values(
            household_id=here,
            id=uuid4(),
            product_id=UUID(neighbour.product),
            location_id=PANTRY,
            count=1,
        ),
        insert(inbox).values(
            household_id=here, id=uuid4(), code="1", scans=1, user_id=USER_ID, created_at=now()
        ),
        update(lots).where(in_household(lots, here)).values(household_id=HOUSEHOLD_ID),
    ):
        with pytest.raises(IntegrityError), transaction(db):
            db.execute(statement)


# The guard that all tests run with


@pytest.mark.parametrize(
    "statement",
    [
        select(parents),
        select(parents).where(parents.c.id == EGGS),
        select(func.count()).select_from(inbox),
        select(parents).where(or_(in_household(parents, HERE), parents.c.id == EGGS)),
        select(parents, products).join_from(products, parents),
        select(parents, products).where(in_household(parents, HERE)),
        select(parents, products).where(
            in_household(parents, HERE), parents.c.id == products.c.parent_id
        ),
        select(parents).where(
            in_household(parents, HERE),
            parents.c.id.in_(select(products.c.parent_id).where(products.c.id == EGGS)),
        ),
        select(events.alias("other")).where(in_household(events, HERE)),
        select(events, events.alias("other")).where(in_household(events, HERE)),
        select(events).where(events.c.household_id == events.c.product_id),
        update(lots).where(lots.c.id == LOT).values(count=1),
        update(lots)
        .where(in_household(lots, HERE), lots.c.product_id.in_(select(products.c.id)))
        .values(count=1),
        delete(products),
    ],
    ids=str,
)
def test_guard_refuses(statement: Any) -> None:
    with pytest.raises(Unscoped):
        check(statement)


@pytest.mark.parametrize(
    "statement",
    [
        select(schema.source_records),
        select(parents).where(in_household(parents, HERE)),
        select(parents, products)
        .join_from(products, parents)
        .where(in_household(products, HERE), in_household(parents, HERE)),
        select(parents, products)
        .join_from(products, parents)
        .where(ever_in_household(products, HERE))
        .execution_options(**WITH_DELETED),
        select(
            events,
            select(func.sum(event_changes.c.delta))
            .where(
                event_changes.c.household_id == events.c.household_id,
                event_changes.c.event_id == events.c.id,
            )
            .scalar_subquery(),
        ).where(in_household(events, HERE)),
        select(users).execution_options(**ALL_HOUSEHOLDS),
        delete(products).where(in_household(products, HERE)),
    ],
    ids=str,
)
def test_guard_accepts(statement: Any) -> None:
    check(statement)


@pytest.mark.parametrize(
    "statement",
    [
        select(parents).where(ever_in_household(parents, HERE)),
        select(parents, products).join_from(products, parents).where(in_household(products, HERE)),
        select(parents).where(
            ever_in_household(parents, HERE),
            or_(parents.c.deleted_at.is_(None), parents.c.id == EGGS),
        ),
        select(parents).where(ever_in_household(parents, HERE), parents.c.deleted_at.is_not(None)),
        select(lots).where(
            in_household(lots, HERE),
            lots.c.product_id.in_(select(products.c.id).where(ever_in_household(products, HERE))),
        ),
        update(products).where(ever_in_household(products, HERE)).values(parent_id=EGGS),
    ],
    ids=str,
)
def test_guard_refuses_what_finds_deleted_products(statement: Any) -> None:
    with pytest.raises(FindsDeleted):
        check(statement)


def test_guard_watches_the_server(db: Connection, monkeypatch: pytest.MonkeyPatch) -> None:
    def forgotten(*_: object) -> object:
        return parents.c.id.is_not(None)

    monkeypatch.setattr(rules, "ever_in_household", forgotten)
    kept.clear()
    with pytest.raises(Unscoped):
        stock.get_stock(db, HOUSEHOLD_ID)

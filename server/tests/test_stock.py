from collections.abc import Generator
from datetime import UTC, datetime, timedelta
from typing import Any
from uuid import UUID, uuid4

import pytest
from conftest import TODAY
from fastapi import FastAPI
from fastapi.testclient import TestClient
from sqlalchemy import Connection, event, insert, update

from tinkeeper.clock import now
from tinkeeper.db import transaction
from tinkeeper.demo import CELLAR, FREEZER, HOUSEHOLD_ID, PANTRY, demo_id
from tinkeeper.schema import lots, parents, products


@pytest.fixture(autouse=True)
def today(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(
        "tinkeeper.stock.now", lambda: datetime(TODAY.year, TODAY.month, TODAY.day, 12, tzinfo=UTC)
    )


@pytest.fixture
def statements(app: FastAPI) -> Generator[list[str]]:
    seen: list[str] = []

    def record(_connection: Any, _cursor: Any, statement: str, *_: Any) -> None:
        seen.append(statement)

    event.listen(app.state.engine, "before_cursor_execute", record)
    yield seen
    event.remove(app.state.engine, "before_cursor_execute", record)


def parent(name: str, **more: Any) -> dict[str, Any]:
    request = {"id": str(uuid4()), "name": name, "default_location_id": str(PANTRY)}
    return request | more


def error(response: Any) -> str:
    return response.json()["error"]["code"]


def names(client: TestClient, query: str) -> list[str]:
    found = client.get("/api/v1/parents", params={"query": query}).json()
    return [item["name"] for item in found]


def items(value: float) -> dict[str, Any]:
    return {"value": value, "unit": "items"}


def test_stock(client: TestClient) -> None:
    stock = client.get("/api/v1/stock").json()
    assert [item["name"] for item in stock["parents"]] == [
        "Apple juice",
        "Canned tomatoes",
        "Chickpeas",
        "Coconut milk",
        "Eggs",
        "Fish fingers",
        "Olive oil",
        "Spaghetti",
        "Tortilla wraps",
    ]
    tomatoes = stock["parents"][1]
    assert (tomatoes["count"], tomatoes["minimum"], tomatoes["is_low"]) == (7, items(4), False)
    assert set(tomatoes["location_ids"]) == {str(PANTRY), str(CELLAR)}
    assert tomatoes["next_expiry"] == (TODAY + timedelta(days=24)).isoformat()
    assert {(p["shape"], p["count"]) for p in tomatoes["packages"]} == {("tin", 4), ("tin", 3)}
    assert [item["name"] for item in stock["parents"] if item["is_low"]] == [
        "Olive oil",
        "Spaghetti",
    ]
    assert [lot["parent"]["name"] for lot in stock["use_soon"]] == [
        "Tortilla wraps",
        "Eggs",
        "Coconut milk",
    ]
    assert len(stock["locations"]) == 4
    assert stock["locations"] == sorted(stock["locations"], key=lambda x: x["name"].casefold())
    assert stock["inbox_count"] == 0


@pytest.mark.parametrize(("days", "shown"), [(-3, True), (0, True), (14, True), (15, False)])
def test_use_soon(client: TestClient, db: Connection, days: int, shown: bool) -> None:
    lot_id = demo_id("lot 6 0")
    with transaction(db):
        expires_on = TODAY + timedelta(days=days)
        db.execute(update(lots).where(lots.c.id == lot_id).values(expires_on=expires_on))
    use_soon = client.get("/api/v1/stock").json()["use_soon"]
    assert (str(lot_id) in [lot["lot_id"] for lot in use_soon]) is shown


def test_empty_parents(client: TestClient, db: Connection) -> None:
    with transaction(db):
        db.execute(update(lots).values(count=0))
    stock = client.get("/api/v1/stock").json()
    # Those with a minimum stay.
    assert [item["name"] for item in stock["parents"]] == [
        "Canned tomatoes",
        "Olive oil",
        "Spaghetti",
    ]
    assert all(item["is_low"] and item["next_expiry"] is None for item in stock["parents"])
    assert stock["use_soon"] == []
    assert names(client, "egg") == ["Eggs"]


def test_number_of_queries_is_fixed(
    client: TestClient, db: Connection, statements: list[str]
) -> None:
    client.get("/api/v1/stock")
    before = len(statements)
    with transaction(db):
        for number in range(20):
            parent_id, product_id = uuid4(), uuid4()
            name = f"parent {number}"
            db.execute(
                insert(parents).values(
                    household_id=HOUSEHOLD_ID,
                    id=parent_id,
                    name=name,
                    name_key=name,
                    default_location_id=PANTRY,
                    asks_for_expiry=False,
                )
            )
            db.execute(
                insert(products).values(
                    household_id=HOUSEHOLD_ID, id=product_id, parent_id=parent_id, created_at=now()
                )
            )
            db.execute(
                insert(lots).values(
                    household_id=HOUSEHOLD_ID,
                    id=uuid4(),
                    product_id=product_id,
                    location_id=PANTRY,
                    count=1,
                )
            )
    statements.clear()
    assert len(client.get("/api/v1/stock").json()["parents"]) == 29
    assert len(statements) == before


def test_locations(client: TestClient) -> None:
    request = {"id": str(uuid4()), "name": "Übersee"}
    assert client.post("/api/v1/locations", json=request).json() == request
    assert client.post("/api/v1/locations", json=request).json() == request
    taken = {"id": str(uuid4()), "name": " übersee "}
    assert error(client.post("/api/v1/locations", json=taken)) == "name_taken"


def test_create_parent(client: TestClient) -> None:
    request = parent("Müesli", minimum=items(2), asks_for_expiry=True)
    created = client.post("/api/v1/parents", json=request).json()
    assert created == request | {
        "count": 0,
        "product_count": 0,
        "held": 0,
        "uncounted": 0,
        "is_low": True,
        "location_ids": [],
        "next_expiry": None,
        "packages": [],
        "missing": {"product_id": request["id"], "shape": "other", "count": 2},
    }
    assert client.post("/api/v1/parents", json=request).json() == created
    change = {key: request.get(key) for key in ("name", "default_location_id", "asks_for_expiry")}
    client.put(f"/api/v1/parents/{request['id']}", json=change | {"minimum": items(3)})
    again = client.post("/api/v1/parents", json=request).json()
    assert (again["id"], again["minimum"]) == (created["id"], items(3))
    assert error(client.post("/api/v1/parents", json=parent("MÜESLI"))) == "name_taken"
    nowhere = parent("Rice", default_location_id=str(uuid4()))
    assert error(client.post("/api/v1/parents", json=nowhere)) == "not_found"


def test_search(client: TestClient) -> None:
    for name in ("Äpfel", "100% juice", "a_b", "Süßstoff"):
        assert client.post("/api/v1/parents", json=parent(name)).status_code == 200
    assert names(client, "äPF") == ["Äpfel"]
    assert names(client, "SÜSS") == ["Süßstoff"]
    assert names(client, "%") == ["100% juice"]
    assert names(client, "_") == ["a_b"]
    assert names(client, "/") == []
    assert names(client, " JUICE ") == ["100% juice", "Apple juice"]
    assert len(names(client, "")) == 13
    assert names(client, "")[:4] == ["100% juice", "a_b", "Äpfel", "Apple juice"]
    assert names(client, "apfel") == ["Äpfel"]
    assert names(client, "mutti") == ["Canned tomatoes"]
    assert names(client, "Cirio chopped") == ["Canned tomatoes"]
    too_long = client.get("/api/v1/parents", params={"query": "x" * 201})
    assert error(too_long) == "invalid_request"


def test_get_parent(client: TestClient) -> None:
    url = f"/api/v1/parents/{demo_id('Canned tomatoes')}"
    detail = client.get(url).json()
    assert detail["parent"]["count"] == 7
    assert sorted(product["display_name"] for product in detail["products"]) == [
        "Chopped tomatoes",
        "Peeled tomatoes",
    ]
    assert detail["last_event"]["product_name"] == "Cirio Chopped tomatoes"
    use = {"type": "use", "id": str(uuid4()), "lot_id": str(demo_id("lot 4 0")), "count": 1}
    client.post("/api/v1/events", json=use)
    assert client.get(url).json()["last_event"]["id"] == use["id"]
    assert error(client.get(f"/api/v1/parents/{uuid4()}")) == "not_found"


def test_parent_without_products(client: TestClient) -> None:
    request = parent("Rice")
    client.post("/api/v1/parents", json=request)
    detail = client.get(f"/api/v1/parents/{request['id']}").json()
    assert (detail["products"], detail["last_event"]) == ([], None)


def test_update_parent(client: TestClient) -> None:
    def put(parent_id: UUID, **more: Any) -> Any:
        settings: dict[str, Any] = {
            "name": "OLIVE oil",
            "default_location_id": str(FREEZER),
            "minimum": None,
            "asks_for_expiry": True,
        }
        return client.put(f"/api/v1/parents/{parent_id}", json=settings | more)

    oil = demo_id("Olive oil")
    updated = put(oil).json()
    assert (updated["name"], updated["minimum"], updated["is_low"]) == ("OLIVE oil", None, False)
    assert (updated["default_location_id"], updated["asks_for_expiry"]) == (str(FREEZER), True)
    assert put(oil, minimum=items(1)).json()["is_low"] is False
    assert put(oil, minimum=items(2)).json()["is_low"] is True
    assert error(put(oil, name="eggs")) == "name_taken"
    assert error(put(oil, default_location_id=str(uuid4()))) == "not_found"
    assert error(put(uuid4(), name="New")) == "not_found"


# Minimums as an amount


def set_minimum(client: TestClient, name: str, value: float, unit: str) -> dict[str, Any]:
    change = {
        "name": name,
        "default_location_id": str(PANTRY),
        "minimum": {"value": value, "unit": unit},
        "asks_for_expiry": False,
    }
    response = client.put(f"/api/v1/parents/{demo_id(name)}", json=change)
    assert response.status_code == 200, response.text
    return response.json()


def test_minimum_by_weight(client: TestClient) -> None:
    """There are 7 tins of 400 g."""
    enough = set_minimum(client, "Canned tomatoes", 2800, "g")
    assert (enough["held"], enough["is_low"], enough["missing"]) == (2800, False, None)
    low = set_minimum(client, "Canned tomatoes", 3500, "g")
    assert (low["held"], low["is_low"], low["missing"]["count"]) == (2800, True, 2)


def test_items_without_a_fitting_size_do_not_count(client: TestClient) -> None:
    volume = set_minimum(client, "Canned tomatoes", 1000, "ml")
    assert (volume["held"], volume["uncounted"], volume["is_low"]) == (0, 7, True)
    assert volume["missing"]["count"] == 1  # nobody can say how many

    product = demo_id("Cirio Chopped tomatoes")
    client.patch(f"/api/v1/products/{product}", json={"clear": ["size"]})
    partly = set_minimum(client, "Canned tomatoes", 2000, "g")
    assert (partly["held"], partly["uncounted"]) == (1600, 3)
    # Drawn as the product that would fill it up.
    assert partly["missing"] == {
        "product_id": str(demo_id("Mutti Peeled tomatoes")),
        "shape": "tin",
        "count": 1,
    }


def test_missing_items_keep_their_shape_when_none_is_left(
    client: TestClient, db: Connection
) -> None:
    with transaction(db):
        db.execute(update(lots).values(count=0))
    low = {item["name"]: item for item in client.get("/api/v1/stock").json()["parents"]}
    assert low["Spaghetti"]["missing"] == {
        "product_id": str(demo_id("Barilla No. 5")),
        "shape": "box",
        "count": 4,
    }


@pytest.mark.parametrize(("value", "unit"), [(1.5, "items"), (0, "g"), (20_000, "items")])
def test_invalid_minimums(client: TestClient, value: float, unit: str) -> None:
    request = parent("Rice", minimum={"value": value, "unit": unit})
    assert error(client.post("/api/v1/parents", json=request)) == "invalid_request"


# Merging


def merge(client: TestClient, name: str, into: str) -> Any:
    return client.post(
        f"/api/v1/parents/{demo_id(name)}/merge", json={"into_id": str(demo_id(into))}
    )


def test_merge(client: TestClient) -> None:
    merged = merge(client, "Chickpeas", "Canned tomatoes").json()
    assert (merged["name"], merged["count"], merged["minimum"]) == ("Canned tomatoes", 12, items(4))
    assert error(client.get(f"/api/v1/parents/{demo_id('Chickpeas')}")) == "not_found"
    detail = client.get(f"/api/v1/parents/{demo_id('Canned tomatoes')}").json()
    assert len(detail["products"]) == 3
    # The history moves along, and the name is free again.
    history = client.get("/api/v1/events").json()["events"]
    assert "Chickpeas" not in {event["parent"]["name"] for event in history}
    assert merge(client, "Chickpeas", "Canned tomatoes").json() == merged  # sent again
    assert client.post("/api/v1/parents", json=parent("Chickpeas")).status_code == 200


def test_merge_takes_over_a_minimum_only_if_there_is_none(client: TestClient) -> None:
    assert merge(client, "Spaghetti", "Chickpeas").json()["minimum"] == items(4)
    assert merge(client, "Olive oil", "Canned tomatoes").json()["minimum"] == items(4)


def test_products_named_after_their_parent_keep_the_name(
    client: TestClient, db: Connection
) -> None:
    product_id = uuid4()
    with transaction(db):
        db.execute(
            insert(products).values(
                household_id=HOUSEHOLD_ID,
                id=product_id,
                parent_id=demo_id("Eggs"),
                created_at=now(),
            )
        )
    merge(client, "Eggs", "Chickpeas")
    detail = client.get(f"/api/v1/parents/{demo_id('Chickpeas')}").json()
    names = {product["id"]: product["display_name"] for product in detail["products"]}
    assert names[str(product_id)] == "Eggs"


def test_merge_errors(client: TestClient) -> None:
    assert error(merge(client, "Eggs", "Eggs")) == "invalid_request"
    assert error(merge(client, "Eggs", "No such thing")) == "not_found"
    assert client.get(f"/api/v1/parents/{demo_id('Eggs')}").status_code == 200

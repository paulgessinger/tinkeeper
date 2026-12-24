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
from tinkeeper.schema import lots, parents, product_edits, products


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
        "Cherries",
        "Chickpeas",
        "Coconut milk",
        "Duck eggs",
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


def test_use_soon_has_the_weight(client: TestClient, db: Connection) -> None:
    lot_id = demo_id("lot 6 0")
    with transaction(db):
        db.execute(update(lots).where(lots.c.id == lot_id).values(expires_on=TODAY, weight=480))
    use_soon = client.get("/api/v1/stock").json()["use_soon"]
    assert [lot["weight"] for lot in use_soon if lot["lot_id"] == str(lot_id)] == [480]
    assert {lot["weight"] for lot in use_soon if lot["lot_id"] != str(lot_id)} == {None}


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
    assert names(client, "egg") == ["Duck eggs", "Eggs"]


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
    assert len(client.get("/api/v1/stock").json()["parents"]) == 31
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
        "total": None,
        "asks_for_weight": False,
        "is_low": True,
        "location_ids": [],
        "next_expiry": None,
        "packages": [],
        "missing": {"product_id": request["id"], "shape": "other", "look": None, "count": 2},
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
    assert len(names(client, "")) == 15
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
        "look": None,
        "count": 1,
    }


def test_chosen_look_is_everywhere(client: TestClient) -> None:
    look = {"drawing": "tin", "palette": "navy"}
    product = str(demo_id("Mutti Peeled tomatoes"))
    client.patch(f"/api/v1/products/{product}", json={"edits": {"look": look}})
    missing = set_minimum(client, "Canned tomatoes", 10_000, "g")
    assert missing["missing"]["look"] == look
    assert [p["look"] for p in missing["packages"] if p["product_id"] == product] == [look]
    assert all(p["look"] is None for p in missing["packages"] if p["product_id"] != product)


def test_missing_items_keep_their_shape_when_none_is_left(
    client: TestClient, db: Connection
) -> None:
    with transaction(db):
        db.execute(update(lots).values(count=0))
    low = {item["name"]: item for item in client.get("/api/v1/stock").json()["parents"]}
    assert low["Spaghetti"]["missing"] == {
        "product_id": str(demo_id("Barilla No. 5")),
        "shape": "box",
        "look": None,
        "count": 4,
    }


@pytest.mark.parametrize(
    ("value", "unit"),
    [
        (1.5, "items"),
        (0, "g"),
        (20_000, "items"),
        (1.5, "pieces"),
        (0.5, "pieces"),
        (10_001, "pieces"),
    ],
)
def test_invalid_minimums(client: TestClient, value: float, unit: str) -> None:
    request = parent("Rice", minimum={"value": value, "unit": unit})
    assert error(client.post("/api/v1/parents", json=request)) == "invalid_request"


# Weights and pieces


CHERRIES = demo_id("Bag of cherries")
BAG_500, BAG_480, FROZEN = (demo_id(f"lot 11 {index}") for index in range(3))
"""One bag, one bag and two bags of 450 g."""


def put_in(client: TestClient, product_id: UUID, count: int = 1, **more: Any) -> dict[str, Any]:
    """The parent product after that."""
    request = {
        "type": "add",
        "id": str(uuid4()),
        "product_id": str(product_id),
        "location_id": str(PANTRY),
        "count": count,
    }
    response = client.post("/api/v1/events", json=request | more)
    assert response.status_code == 200, response.text
    return response.json()["parent"]


def new_product(client: TestClient, parent_id: UUID, size: dict[str, Any] | None = None) -> UUID:
    product_id = uuid4()
    request = {"id": str(product_id), "parent_id": str(parent_id), "edits": {"size": size}}
    assert client.post("/api/v1/products", json=request).status_code == 200
    return product_id


def grams(value: float) -> dict[str, Any]:
    return {"value": value, "unit": "g"}


def pieces(value: float) -> dict[str, Any]:
    return {"value": value, "unit": "pieces"}


def total(client: TestClient, name: str) -> dict[str, Any] | None:
    return client.get(f"/api/v1/parents/{demo_id(name)}").json()["parent"]["total"]


def test_minimum_with_weighed_unweighed_and_sized_items(client: TestClient, db: Connection) -> None:
    with transaction(db):  # Times are whole seconds, and the new product has to be the last
        db.execute(update(products).values(created_at=now() - timedelta(days=1)))
    enough = set_minimum(client, "Cherries", 1880, "g")
    assert (enough["held"], enough["uncounted"], enough["missing"]) == (1880, 0, None)

    put_in(client, CHERRIES, 3)  # not weighed
    sized = new_product(client, demo_id("Cherries"), grams(200))
    put_in(client, sized, 2)
    # The weight comes before the size, also for some of the items of a product.
    low = put_in(client, sized, 1, weight=150)
    assert (low["count"], low["held"], low["uncounted"]) == (10, 2430, 3)
    assert low["missing"] is None

    low = set_minimum(client, "Cherries", 3000, "g")
    # Four of the last product, whose items hold 183 g on average.
    assert (low["is_low"], low["missing"]["product_id"]) == (True, str(sized))
    assert low["missing"]["count"] == 4
    volume = set_minimum(client, "Cherries", 1000, "ml")
    assert (volume["held"], volume["uncounted"], volume["missing"]["count"]) == (0, 10, 1)
    count = set_minimum(client, "Cherries", 12, "items")
    assert (count["held"], count["uncounted"], count["missing"]["count"]) == (10, 0, 2)


def test_missing_weighed_items(client: TestClient, db: Connection) -> None:
    """The bags weigh 470 g on average."""
    assert set_minimum(client, "Cherries", 1880 + 471, "g")["missing"]["count"] == 2
    with transaction(db):
        db.execute(update(lots).values(count=0))
    # Nobody can say how many, because none is left.
    low = set_minimum(client, "Cherries", 1000, "g")
    assert (low["held"], low["missing"]["count"]) == (0, 1)


def test_a_weight_does_not_count_as_another_unit(client: TestClient) -> None:
    summary = put_in(client, demo_id("Rauch Apple juice"), 1, weight=1040)
    assert summary["total"] is None  # g and ml
    volume = set_minimum(client, "Apple juice", 7000, "ml")
    assert (volume["held"], volume["uncounted"], volume["is_low"]) == (7000, 0, False)
    weight = set_minimum(client, "Apple juice", 1000, "g")
    assert (weight["held"], weight["uncounted"]) == (1040, 6)


def test_minimum_in_pieces(client: TestClient) -> None:
    low = set_minimum(client, "Duck eggs", 18, "pieces")
    assert (low["minimum"], low["held"], low["is_low"]) == (pieces(18), 6, True)
    assert low["missing"] == {
        "product_id": str(demo_id("Coop Duck eggs")),
        "shape": "tray",
        "look": None,
        "count": 2,
    }
    ten = new_product(client, demo_id("Duck eggs"), pieces(10))
    enough = put_in(client, ten, 2)
    assert (enough["held"], enough["is_low"], enough["total"]) == (26, False, pieces(26))
    unknown = new_product(client, demo_id("Duck eggs"))
    enough = put_in(client, unknown, 4)
    assert (enough["held"], enough["uncounted"], enough["total"]) == (26, 4, None)
    # Pieces of a box that was weighed still count.
    weighed = put_in(client, ten, 1, weight=700)
    assert (weighed["held"], weighed["uncounted"]) == (36, 4)


def test_total(client: TestClient, db: Connection) -> None:
    assert total(client, "Cherries") == grams(1880)
    assert total(client, "Canned tomatoes") == grams(2800)
    assert total(client, "Apple juice") == {"value": 6000, "unit": "ml"}
    assert total(client, "Duck eggs") == pieces(6)
    # A weight and sizes in grams
    tomatoes = demo_id("Mutti Peeled tomatoes")
    assert put_in(client, tomatoes, 1, weight=250)["total"] == grams(3050)
    # One item that is not known
    assert put_in(client, CHERRIES)["total"] is None
    # Different units
    drink = new_product(client, demo_id("Canned tomatoes"), {"value": 200, "unit": "ml"})
    assert total(client, "Canned tomatoes") == grams(3050)  # not at home yet
    assert put_in(client, drink)["total"] is None
    # Nothing at home
    with transaction(db):
        db.execute(update(lots).values(count=0))
    assert total(client, "Cherries") is None
    assert total(client, "Duck eggs") is None


def test_large_totals(client: TestClient) -> None:
    """More than one product can have."""
    sack = new_product(client, demo_id("Duck eggs"), pieces(10_000))
    assert put_in(client, sack, 10_000)["total"] == pieces(100_000_006)
    absurd = new_product(client, demo_id("Cherries"), grams(1e308))
    assert put_in(client, absurd, 10_000)["total"] is None


def test_tiny_sizes(client: TestClient, db: Connection) -> None:
    body = {"id": str(uuid4()), "parent_id": str(demo_id("Eggs")), "edits": {"size": grams(1e-9)}}
    assert client.post("/api/v1/products", json=body).status_code == 422

    # One that is stored already must not break everything.
    rice = parent("Rice", minimum=grams(1e7))
    client.post("/api/v1/parents", json=rice)
    product = new_product(client, UUID(rice["id"]), grams(1))
    for size in (5e-324, 1e-16):
        with transaction(db):
            tiny = {"value": size, "unit": "g"}
            edit = product_edits
            this = (edit.c.product_id == product) & (edit.c.field == "size")
            db.execute(update(edit).where(this).values(value=tiny))
        stocked = client.get("/api/v1/stock").json()["parents"]
        (shown,) = [entry for entry in stocked if entry["name"] == "Rice"]
        assert shown["missing"]["count"] == 10_000


def test_asks_for_weight(client: TestClient) -> None:
    request = parent("Grapes", asks_for_weight=True)
    assert client.post("/api/v1/parents", json=request).json()["asks_for_weight"] is True
    assert client.post("/api/v1/parents", json=parent("Rice")).json()["asks_for_weight"] is False

    change = {key: request[key] for key in ("name", "default_location_id")}
    change |= {"minimum": None, "asks_for_expiry": False}
    url = f"/api/v1/parents/{request['id']}"
    for more, expected in (
        ({}, True),  # An older app does not know it
        ({"asks_for_weight": None}, True),
        ({"asks_for_weight": False}, False),
        ({}, False),
        ({"asks_for_weight": True}, True),
    ):
        assert client.put(url, json=change | more).json()["asks_for_weight"] is expected


def test_merge_keeps_weights_and_the_setting(client: TestClient) -> None:
    merged = merge(client, "Cherries", "Canned tomatoes").json()
    assert (merged["asks_for_weight"], merged["count"]) == (False, 11)
    assert merged["total"] == grams(2800 + 1880)
    detail = client.get(f"/api/v1/parents/{demo_id('Canned tomatoes')}").json()
    found = {lot["id"]: lot["weight"] for product in detail["products"] for lot in product["lots"]}
    assert (found[str(BAG_500)], found[str(BAG_480)], found[str(FROZEN)]) == (500, 480, 450)
    assert merge(client, "Chickpeas", "Canned tomatoes").json()["asks_for_weight"] is False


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

"""The list of all products, and deleting products and parent products."""

from collections.abc import Generator
from concurrent.futures import ThreadPoolExecutor
from threading import Barrier
from typing import Any
from uuid import UUID, uuid4

import pytest
from conftest import lot_of
from fastapi import FastAPI
from fastapi.testclient import TestClient
from sqlalchemy import Connection, func, insert, select, text, update
from sqlalchemy import event as sqlalchemy_event
from test_events import add, assert_counts_add_up, correct, fail, move, send, take, undo, weigh
from test_inbox import item, put_in, resolution, resolve
from test_stock import error, items, merge, names, parent

from tinkeeper import admin, kept
from tinkeeper.clock import now
from tinkeeper.db import transaction
from tinkeeper.demo import CELLAR, FREEZER, FRIDGE, HOUSEHOLD_ID, PANTRY, demo_id
from tinkeeper.openfoodfacts import SOURCE
from tinkeeper.schema import barcodes, households, lots, parents, products, source_records

OIL, OIL_PARENT, OIL_LOT = demo_id("Monini Classico"), demo_id("Olive oil"), lot_of(1, 0)
"""One bottle of the only product. The parent product has a minimum of 2."""
MUTTI, CIRIO = demo_id("Mutti Peeled tomatoes"), demo_id("Cirio Chopped tomatoes")
TOMATOES, EGGS = demo_id("Canned tomatoes"), demo_id("Eggs")
CODE = "3017620422003"


@pytest.fixture(autouse=True)
def counts_add_up(db: Connection) -> Generator[None]:
    yield
    assert_counts_add_up(db)


def delete(client: TestClient, kind: str, some_id: UUID | str) -> Any:
    return client.delete(f"/api/v1/{kind}/{some_id}")


def deleted(client: TestClient, kind: str, some_id: UUID | str) -> None:
    response = delete(client, kind, some_id)
    assert (response.status_code, response.content) == (204, b""), response.text


def use_up(client: TestClient, db: Connection, product_id: UUID) -> list[dict[str, Any]]:
    """The events."""
    db.rollback()
    found = db.execute(
        select(lots.c.id, lots.c.count.label("items")).where(
            lots.c.product_id == product_id, lots.c.count > 0
        )
    ).all()
    db.rollback()
    return [send(client, take(row.id, row.items))["event"] for row in found]


def new_product(client: TestClient, parent_id: UUID | str = EGGS, **more: Any) -> str:
    request = {"id": str(uuid4()), "parent_id": str(parent_id)} | more
    response = client.post("/api/v1/products", json=request)
    assert response.status_code == 200, response.text
    return request["id"]


def new_parent(client: TestClient, name: str, **more: Any) -> str:
    response = client.post("/api/v1/parents", json=parent(name, **more))
    assert response.status_code == 200, response.text
    return response.json()["id"]


def everything(client: TestClient) -> dict[str, list[str]]:
    """The names of all parent products, with those of their products."""
    found = client.get("/api/v1/products").json()["parents"]
    return {
        entry["parent"]["name"]: [product["display_name"] for product in entry["products"]]
        for entry in found
    }


def history(client: TestClient) -> list[dict[str, Any]]:
    return client.get("/api/v1/events", params={"limit": 200}).json()["events"]


def history_of(client: TestClient, product_id: UUID | str) -> list[dict[str, Any]]:
    return [event for event in history(client) if event["product_id"] == str(product_id)]


def stored(db: Connection) -> list[Any]:
    db.rollback()
    return [
        sorted(map(repr, db.execute(select(table)).all())) for table in (parents, products, lots)
    ]


# The list


def test_list(client: TestClient, db: Connection) -> None:
    new_parent(client, "Äpfel")
    unused = new_parent(client, "Rice")
    new_product(client, unused, edits={"name": "Basmati"})
    use_up(client, db, demo_id("Coop Duck eggs"))

    listed = client.get("/api/v1/products").json()["parents"]
    found = [entry["parent"]["name"] for entry in listed]
    assert found[:3] == ["Äpfel", "Apple juice", "Canned tomatoes"]
    assert len(found) == 13
    assert found == names(client, "")
    by_name = everything(client)
    assert by_name["Äpfel"] == []
    assert by_name["Rice"] == ["Basmati"]
    assert by_name["Duck eggs"] == ["Duck eggs"]
    assert sorted(by_name["Canned tomatoes"]) == ["Chopped tomatoes", "Peeled tomatoes"]
    for entry in listed:
        detail = client.get(f"/api/v1/parents/{entry['parent']['id']}").json()
        assert entry == {key: detail[key] for key in ("parent", "products")}


def test_number_of_queries_is_fixed(app: FastAPI, client: TestClient) -> None:
    statements: list[str] = []

    def record(_connection: Any, _cursor: Any, statement: str, *_: Any) -> None:
        statements.append(statement)

    sqlalchemy_event.listen(app.state.engine, "before_cursor_execute", record)
    kept.clear()
    client.get("/api/v1/products")
    before = len(statements)
    client.get("/api/v1/products")
    assert len(statements) - before < 5, "It is kept in memory"
    for number in range(10):
        new_product(client, new_parent(client, f"parent {number}"))
    statements.clear()
    kept.clear()
    assert len(everything(client)) == 21
    assert len(statements) == before
    sqlalchemy_event.remove(app.state.engine, "before_cursor_execute", record)


# Deleting


def test_delete_a_product(client: TestClient, db: Connection) -> None:
    use_up(client, db, CIRIO)
    for _ in range(2):
        deleted(client, "products", CIRIO)
        assert everything(client)["Canned tomatoes"] == ["Peeled tomatoes"]
    detail = client.get(f"/api/v1/parents/{TOMATOES}").json()
    assert [product["id"] for product in detail["products"]] == [str(MUTTI)]
    assert (detail["parent"]["product_count"], detail["parent"]["count"]) == (1, 4)
    assert detail["last_event"]["product_id"] == str(MUTTI)
    assert names(client, "cirio") == []


def test_the_parent_stays_without_its_last_product(client: TestClient, db: Connection) -> None:
    use_up(client, db, OIL)
    deleted(client, "products", OIL)
    assert everything(client)["Olive oil"] == []
    detail = client.get(f"/api/v1/parents/{OIL_PARENT}").json()
    assert (detail["products"], detail["last_event"]) == ([], None)
    # Drawn like one that never had a product
    assert detail["parent"]["missing"] == {
        "product_id": str(OIL_PARENT),
        "shape": "other",
        "look": None,
        "count": 2,
    }


def test_delete_a_parent(client: TestClient, db: Connection) -> None:
    for product_id in (MUTTI, CIRIO):
        use_up(client, db, product_id)
    for _ in range(2):  # The minimum does not matter
        deleted(client, "parents", TOMATOES)
        assert "Canned tomatoes" not in everything(client)
    stock = client.get("/api/v1/stock").json()
    assert "Canned tomatoes" not in [item["name"] for item in stock["parents"]]
    assert names(client, "tomatoes") == names(client, "mutti") == []
    # Its products are deleted as well, so that is no error either.
    deleted(client, "products", MUTTI)


def test_only_the_products_somebody_knows_of(client: TestClient, db: Connection) -> None:
    """Somebody else may have added one since the list was loaded."""
    for product_id in (MUTTI, CIRIO):
        use_up(client, db, product_id)
    new_product(client, TOMATOES)
    before = stored(db), client.get("/api/v1/products").json()
    path = f"/api/v1/parents/{TOMATOES}"
    response = client.delete(path, params={"product_count": 2})
    assert (response.status_code, error(response)) == (409, "products_changed")
    assert (stored(db), client.get("/api/v1/products").json()) == before
    assert client.delete(path, params={"product_count": -1}).status_code == 422
    for _ in range(2):  # Also when the answer was lost
        assert client.delete(path, params={"product_count": 3}).status_code == 204
    assert "Canned tomatoes" not in everything(client)


def test_delete_a_parent_without_products(client: TestClient) -> None:
    rice = new_parent(client, "Rice")
    deleted(client, "parents", rice)
    assert "Rice" not in everything(client)


def test_unknown_ids(client: TestClient) -> None:
    for kind, other in (("products", EGGS), ("parents", MUTTI)):
        for some_id in (uuid4(), other):
            response = delete(client, kind, some_id)
            assert (response.status_code, error(response)) == (404, "not_found")


def test_refused_while_something_is_at_home(client: TestClient, db: Connection) -> None:
    use_up(client, db, CIRIO)
    before = stored(db), client.get("/api/v1/products").json()
    # The one without stock stays as well.
    for kind, some_id in (("products", MUTTI), ("parents", TOMATOES)):
        response = delete(client, kind, some_id)
        assert (response.status_code, error(response)) == (409, "still_in_stock")
    assert (stored(db), client.get("/api/v1/products").json()) == before


def test_everything_else_does_not_find_them(client: TestClient, db: Connection) -> None:
    use_up(client, db, OIL)
    deleted(client, "parents", OIL_PARENT)
    before = stored(db)
    settings = {"default_location_id": str(PANTRY), "minimum": None, "asks_for_expiry": False}
    for method, path, body in (
        ("GET", f"parents/{OIL_PARENT}", None),
        ("PUT", f"parents/{OIL_PARENT}", settings | {"name": "New"}),
        ("POST", f"parents/{EGGS}/merge", {"into_id": str(OIL_PARENT)}),
        ("POST", "parents", parent("Olive oil", id=str(OIL_PARENT))),  # sent again
        ("POST", "products", {"id": str(uuid4()), "parent_id": str(OIL_PARENT)}),
        ("POST", "products", {"id": str(OIL), "parent_id": str(EGGS)}),  # sent again
        ("PATCH", f"products/{OIL}", {"edits": {"name": "New"}}),
        ("PATCH", f"products/{OIL}", {"parent_id": str(EGGS)}),
        ("PATCH", f"products/{MUTTI}", {"parent_id": str(OIL_PARENT)}),
        ("POST", f"products/{OIL}/barcodes", {"code": CODE}),
    ):
        response = client.request(method, f"/api/v1/{path}", json=body)
        assert (response.status_code, error(response)) == (404, "not_found"), (method, path)
    for request in (
        add(OIL),
        take(OIL_LOT),
        take(OIL_LOT, kind="discard"),
        move(OIL_LOT, FREEZER, 1),
        weigh(OIL_LOT, 500, 1),
        correct(OIL_LOT, 1),
        correct(OIL_LOT, -1),
    ):
        fail(client, request, "not_found")
    assert stored(db) == before


def test_merging_a_deleted_parent_changes_nothing(client: TestClient, db: Connection) -> None:
    """Like one that was merged before."""
    use_up(client, db, OIL)
    deleted(client, "parents", OIL_PARENT)
    before = stored(db)
    merged = merge(client, "Olive oil", "Eggs").json()
    assert (merged["name"], merged["minimum"], merged["product_count"]) == ("Eggs", None, 1)
    assert stored(db) == before


# Names and barcodes can be used again


def test_the_name_is_free_again(client: TestClient, db: Connection) -> None:
    use_up(client, db, OIL)
    for number in range(3):
        assert error(client.post("/api/v1/parents", json=parent("OLIVE oil"))) == "name_taken"
        some_id = OIL_PARENT if number == 0 else names_and_ids(client)["Olive oil"]
        deleted(client, "parents", some_id)
        new_parent(client, "Olive oil")
    settings = {"default_location_id": str(PANTRY), "minimum": None, "asks_for_expiry": False}
    renamed = client.put(f"/api/v1/parents/{EGGS}", json=settings | {"name": "olive oil"})
    assert error(renamed) == "name_taken"
    # A deleted product with this name does not count for finding the new parent product.
    assert names(client, "monini") == []


def names_and_ids(client: TestClient) -> dict[str, str]:
    found = client.get("/api/v1/products").json()["parents"]
    return {entry["parent"]["name"]: entry["parent"]["id"] for entry in found}


def test_the_barcode_starts_over(client: TestClient, db: Connection) -> None:
    with transaction(db):
        db.execute(
            insert(source_records).values(
                source=SOURCE,
                code=CODE,
                payload={"code": CODE, "product_name": "Olive oil", "brands": "Theirs"},
                fetched_at=now(),
            )
        )
    first = new_product(client, OIL_PARENT, barcode={"code": CODE})
    assert client.get(f"/api/v1/barcodes/{CODE}").json()["status"] == "known"
    deleted(client, "products", first)
    found = client.get(f"/api/v1/barcodes/{CODE}").json()
    assert (found["status"], found["info"]["brand"]) == ("found", "Theirs")
    assert found["suggested_parent"]["id"] == str(OIL_PARENT)

    use_up(client, db, OIL)
    deleted(client, "parents", OIL_PARENT)
    assert client.get(f"/api/v1/barcodes/{CODE}").json()["suggested_parent"] is None
    second = new_product(client, barcode={"code": CODE})
    assert client.get(f"/api/v1/barcodes/{CODE}").json()["product"]["id"] == second


def test_a_location_can_be_deleted_afterwards(client: TestClient, db: Connection) -> None:
    rice = new_parent(client, "Rice", default_location_id=str(FRIDGE))
    with pytest.raises(admin.LocationInUse):
        admin.delete_location(db, HOUSEHOLD_ID, FRIDGE)
    deleted(client, "parents", rice)
    admin.delete_location(db, HOUSEHOLD_ID, FRIDGE)


def test_a_household_can_be_deleted_afterwards(client: TestClient, db: Connection) -> None:
    use_up(client, db, OIL)
    deleted(client, "parents", OIL_PARENT)
    admin.delete_household(db, HOUSEHOLD_ID)
    assert db.scalar(select(func.count()).select_from(households)) == 0


# History


def test_history_keeps_the_names(client: TestClient, db: Connection) -> None:
    """Also those that came from the barcode's record or the parent product."""
    with transaction(db):
        payload = {"product_name": "Theirs", "brands": "Ferrero"}
        db.execute(
            insert(source_records).values(
                source=SOURCE, code=CODE, payload=payload, fetched_at=now()
            )
        )
    looked_up = new_product(client, OIL_PARENT, barcode={"code": CODE})
    nameless = new_product(client, OIL_PARENT, edits={"brand": "Bertolli"})
    cleared = new_product(client, OIL_PARENT, barcode={"code": "96385074"})
    client.patch(f"/api/v1/products/{cleared}", json={"clear": ["name", "brand"]})
    ids = [str(OIL), looked_up, nameless, cleared]
    for product_id in ids[1:]:
        send(client, add(UUID(product_id)))
    for product_id in ids:
        use_up(client, db, UUID(product_id))

    before = history(client)
    assert {event["product_name"] for event in before if event["product_id"] in ids} == {
        "Monini Classico",
        "Ferrero Theirs",
        "Bertolli Olive oil",
        "Olive oil",
    }
    assert not any(event["parent_deleted"] for event in before)

    for product_id in ids[1:]:
        deleted(client, "products", product_id)
    assert history(client) == before  # Their parent product is still there

    deleted(client, "parents", OIL_PARENT)
    new_parent(client, "Olive oil")
    gone = [event | {"parent_deleted": event["product_id"] in ids} for event in before]
    assert history(client) == gone
    assert db.scalar(select(func.count()).select_from(barcodes)) == 10


def test_history_after_the_parent_changes(client: TestClient, db: Connection) -> None:
    """A deleted product keeps its name when its parent product gets another one."""
    product_id = new_product(client)
    send(client, add(UUID(product_id)))
    use_up(client, db, UUID(product_id))
    deleted(client, "products", product_id)
    settings = {"default_location_id": str(PANTRY), "minimum": None, "asks_for_expiry": False}
    client.put(f"/api/v1/parents/{EGGS}", json=settings | {"name": "Hen's eggs"})
    for event in history_of(client, product_id):
        assert (event["product_name"], event["parent"]["name"]) == ("Eggs", "Hen's eggs")

    # The history of deleted products moves along when parent products are merged.
    assert merge(client, "Eggs", "Chickpeas").status_code == 200
    found = history_of(client, product_id)
    assert len(found) == 2
    for event in found:
        assert (event["product_name"], event["parent"]["name"]) == ("Eggs", "Chickpeas")
        assert event["parent_deleted"] is False
    assert sorted(everything(client)["Chickpeas"]) == ["Chickpeas", "Free-range eggs"]


def test_undo_is_refused(client: TestClient, db: Connection) -> None:
    (used,) = use_up(client, db, OIL)
    reversal = undo(used)
    send(client, reversal)
    (used_again,) = use_up(client, db, OIL)
    deleted(client, "products", OIL)
    before = stored(db)
    for event in (used, used_again, history_of(client, OIL)[-1]):
        fail(client, undo(event), "cannot_undo")
    assert stored(db) == before
    # What was stored before is no new change.
    assert send(client, reversal)["replayed"] is True


def test_resending_an_event_afterwards(client: TestClient, db: Connection) -> None:
    """The phone may not have got the answer before someone else deleted the product."""
    request = add(OIL, CELLAR)
    first = send(client, request)
    use_up(client, db, OIL)
    deleted(client, "parents", OIL_PARENT)
    again = send(client, request)
    assert again["replayed"] is True
    assert again["event"] == first["event"] | {"parent_deleted": True}
    assert [lot["count"] for lot in again["lots"]] == [0]
    summary = again["parent"]
    assert (summary["id"], summary["name"]) == (str(OIL_PARENT), "Olive oil")
    assert (summary["count"], summary["is_low"], summary["missing"]) == (0, False, None)
    fail(client, request | {"count": 2}, "id_reused")


# Inbox


def test_inbox(client: TestClient, db: Connection) -> None:
    code = "4000000000013"
    with transaction(db):
        db.execute(update(barcodes).where(barcodes.c.product_id == OIL).values(code=code))
    done, waiting = put_in(client, item(code)), put_in(client, item(code))
    request = resolution(OIL)
    result = resolve(client, done["id"], request).json()
    use_up(client, db, OIL)
    deleted(client, "products", OIL)

    # It stays sorted out, also when that is sent again.
    fail(client, undo(result["event"]), "cannot_undo")
    again = resolve(client, done["id"], request).json()
    assert (again["replayed"], again["event"]) == (True, result["event"])
    assert error(resolve(client, done["id"], resolution(EGGS))) == "already_resolved"
    assert client.get("/api/v1/inbox").json() == [waiting]
    # The other one can only go into something else.
    assert error(resolve(client, waiting["id"], resolution(OIL))) == "not_found"
    second = new_product(client, OIL_PARENT, barcode={"code": code})
    assert resolve(client, waiting["id"], resolution(UUID(second))).status_code == 200


# At the same time


@pytest.mark.parametrize("kind", ["products", "parents"])
def test_deleting_while_someone_puts_one_in(client: TestClient, db: Connection, kind: str) -> None:
    for number in range(8):
        parent_id = new_parent(client, f"Rice {number}")
        product_id = new_product(client, parent_id)
        barrier = Barrier(2)

        def put(product_id: str = product_id, barrier: Barrier = barrier) -> Any:
            barrier.wait()
            return client.post("/api/v1/events", json=add(UUID(product_id)))

        def remove(
            some_id: str = product_id if kind == "products" else parent_id,
            barrier: Barrier = barrier,
        ) -> Any:
            barrier.wait()
            return delete(client, kind, some_id)

        with ThreadPoolExecutor(2) as pool:
            added, removed = pool.submit(put), pool.submit(remove)
        answers = added.result(), removed.result()
        if answers[0].status_code == 200:
            assert error(answers[1]) == "still_in_stock"
        else:
            assert (error(answers[0]), answers[1].status_code) == ("not_found", 204)
    db.rollback()
    of_deleted = (
        select(lots.c.id)
        .join_from(lots, products)
        .where(products.c.deleted_at.is_not(None), lots.c.count > 0)
    )
    assert db.execute(of_deleted).all() == []


def test_deletes_at_the_same_time(client: TestClient, db: Connection) -> None:
    use_up(client, db, OIL)
    barrier = Barrier(4)

    def remove(_number: int) -> int:
        barrier.wait()
        return delete(client, "parents", OIL_PARENT).status_code

    with ThreadPoolExecutor(4) as pool:
        assert list(pool.map(remove, range(4))) == [204] * 4


def test_the_database_keeps_a_location_for_what_is_there(db: Connection) -> None:
    db.rollback()
    with pytest.raises(Exception, match="ck_parents_default_location"), transaction(db):
        db.execute(text("UPDATE parents SET default_location_id = NULL"))


def test_minimums_do_not_come_back(client: TestClient, db: Connection) -> None:
    """A new parent product with the name of a deleted one starts over."""
    use_up(client, db, OIL)
    deleted(client, "parents", OIL_PARENT)
    new_parent(client, "Olive oil")
    (found,) = client.get("/api/v1/parents", params={"query": "olive"}).json()
    assert (found["minimum"], found["product_count"]) == (None, 0)
    assert items(2) not in [item["minimum"] for item in client.get("/api/v1/parents").json()]

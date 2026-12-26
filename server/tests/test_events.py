from collections.abc import Generator
from concurrent.futures import ThreadPoolExecutor
from threading import Barrier
from typing import Any
from uuid import UUID, uuid4

import pytest
from conftest import lot_of
from fastapi.testclient import TestClient
from httpx2 import Response
from sqlalchemy import Connection, func, insert, select

from tinkeeper.clock import now
from tinkeeper.db import transaction
from tinkeeper.demo import CELLAR, FREEZER, HOUSEHOLD_ID, PANTRY, demo_id
from tinkeeper.schema import event_changes, events, lots, products

CHERRIES = demo_id("Bag of cherries")
BAG_500 = lot_of(11, 0)
BAG_480 = lot_of(11, 1)
"""Hold one bag each, in the pantry, without a date."""
FROZEN = lot_of(11, 2)
"""Holds two bags of 450 g."""
EGGS = demo_id("Coop Duck eggs")
EGGS_LOT = lot_of(12, 0)
"""Holds one box of 6."""
JUICE = demo_id("Rauch Apple juice")
OIL = demo_id("Monini Classico")
OIL_LOT = lot_of(1, 0)
"""Holds one bottle."""
JUICE_LOT = lot_of(3, 0)
"""Holds six cartons in the cellar."""
SPAGHETTI_LOT = lot_of(2, 0)
"""Holds two boxes."""


def assert_counts_add_up(db: Connection) -> None:
    db.rollback()
    wrong = db.execute(
        select(lots.c.id)
        .outerjoin_from(lots, event_changes)
        .group_by(lots.c.id)
        .having(lots.c.count != func.coalesce(func.sum(event_changes.c.delta), 0))
    ).all()
    assert wrong == []


@pytest.fixture(autouse=True)
def counts_add_up(db: Connection) -> Generator[None]:
    yield
    assert_counts_add_up(db)


def add(product_id: UUID = JUICE, location_id: UUID = PANTRY, **more: Any) -> dict[str, Any]:
    request = {
        "type": "add",
        "id": str(uuid4()),
        "product_id": str(product_id),
        "location_id": str(location_id),
        "count": 1,
    }
    return request | more


def take(lot_id: UUID | str = OIL_LOT, count: int = 1, kind: str = "use") -> dict[str, Any]:
    return {"type": kind, "id": str(uuid4()), "lot_id": str(lot_id), "count": count}


def move(lot_id: UUID, location_id: UUID, count: int) -> dict[str, Any]:
    return {
        "type": "move",
        "id": str(uuid4()),
        "lot_id": str(lot_id),
        "location_id": str(location_id),
        "count": count,
    }


def date(lot_id: UUID, expires_on: str | None, count: int) -> dict[str, Any]:
    return {
        "type": "set_expiry",
        "id": str(uuid4()),
        "lot_id": str(lot_id),
        "expires_on": expires_on,
        "count": count,
    }


def weigh(lot_id: UUID | str, weight: int | None, count: int) -> dict[str, Any]:
    return {
        "type": "set_weight",
        "id": str(uuid4()),
        "lot_id": str(lot_id),
        "weight": weight,
        "count": count,
    }


def correct(lot_id: UUID, delta: int) -> dict[str, Any]:
    return {"type": "correct", "id": str(uuid4()), "lot_id": str(lot_id), "delta": delta}


def undo(event: dict[str, Any]) -> dict[str, Any]:
    return {"type": "undo", "id": str(uuid4()), "event_id": event["id"]}


def send(client: TestClient, request: dict[str, Any]) -> dict[str, Any]:
    response = client.post("/api/v1/events", json=request)
    assert response.status_code == 200, response.text
    return response.json()


def fail(client: TestClient, request: dict[str, Any], code: str) -> None:
    response = client.post("/api/v1/events", json=request)
    assert response.json().get("error", {}).get("code") == code, response.text


def send_together(client: TestClient, requests: list[dict[str, Any]]) -> list[Response]:
    barrier = Barrier(len(requests))

    def post(request: dict[str, Any]) -> Response:
        barrier.wait()
        return client.post("/api/v1/events", json=request)

    with ThreadPoolExecutor(len(requests)) as pool:
        return list(pool.map(post, requests))


def count_of(db: Connection, lot_id: UUID) -> int:
    db.rollback()
    return db.execute(select(lots.c.count).where(lots.c.id == lot_id)).scalar_one()


@pytest.mark.parametrize("expires_on", [None, "2027-05-01"])
def test_add_creates_a_lot_once(client: TestClient, expires_on: str | None) -> None:
    first = send(client, add(expires_on=expires_on, count=2))
    second = send(client, add(expires_on=expires_on, count=3))
    (lot,) = second["lots"]
    assert lot["id"] == first["lots"][0]["id"]
    assert (lot["count"], lot["expires_on"]) == (5, expires_on)
    assert first["replayed"] is False
    assert second["event"]["delta"] == 3
    assert second["event"]["product_name"] == "Rauch Apple juice"
    assert second["event"]["user_name"] == "Demo"
    assert second["parent"]["count"] == 11
    assert set(second["parent"]["location_ids"]) == {str(PANTRY), str(CELLAR)}
    assert send(client, add(location_id=FREEZER))["lots"][0]["id"] != lot["id"]


@pytest.mark.parametrize("kind", ["use", "discard"])
def test_take(client: TestClient, kind: str) -> None:
    result = send(client, take(kind=kind))
    assert (result["event"]["type"], result["event"]["delta"]) == (kind, -1)
    assert result["lots"][0]["count"] == 0
    parent = result["parent"]
    assert (parent["count"], parent["is_low"]) == (0, True)
    assert (parent["packages"], parent["location_ids"]) == ([], [])
    fail(client, take(kind=kind), "not_enough_stock")


def test_taking_too_much_changes_nothing(client: TestClient, db: Connection) -> None:
    fail(client, take(SPAGHETTI_LOT, 3), "not_enough_stock")
    assert count_of(db, SPAGHETTI_LOT) == 2


def test_correct(client: TestClient, db: Connection) -> None:
    assert send(client, correct(SPAGHETTI_LOT, 3))["lots"][0]["count"] == 5
    assert send(client, correct(SPAGHETTI_LOT, -5))["event"]["delta"] == -5
    fail(client, correct(SPAGHETTI_LOT, -1), "not_enough_stock")
    fail(client, correct(SPAGHETTI_LOT, 0), "invalid_request")
    assert count_of(db, SPAGHETTI_LOT) == 0


def test_unknown_references(client: TestClient) -> None:
    fail(client, add(product_id=uuid4()), "not_found")
    fail(client, add(location_id=uuid4()), "not_found")
    fail(client, take(uuid4()), "not_found")
    fail(client, undo({"id": str(uuid4())}), "not_found")


def test_resending_a_use_that_emptied_the_lot(client: TestClient, db: Connection) -> None:
    request = take()
    first, again = send(client, request), send(client, request)
    assert again == first | {"replayed": True}
    assert count_of(db, OIL_LOT) == 0


def test_resending_returns_current_counts(client: TestClient) -> None:
    request = add()
    first = send(client, request)
    send(client, add(count=4))
    # Leaving out an optional field is the same as null.
    again = send(client, request | {"expires_on": None})
    assert again["event"] == first["event"]
    assert again["lots"][0]["count"] == 5
    assert again["parent"]["count"] == 11


def test_resending_after_an_undo(client: TestClient) -> None:
    request = add()
    reversal = undo(send(client, request)["event"])
    send(client, reversal)
    again = send(client, request)
    assert (again["replayed"], again["lots"][0]["count"]) == (True, 0)
    assert again["event"]["undone_by"] == reversal["id"]
    assert send(client, reversal)["replayed"] is True


def test_reused_id(client: TestClient, db: Connection) -> None:
    request = add()
    send(client, request)
    fail(client, request | {"count": 2}, "id_reused")
    fail(client, request | {"expires_on": "2027-01-01"}, "id_reused")
    fail(client, take(SPAGHETTI_LOT) | {"id": request["id"]}, "id_reused")
    fail(client, correct(SPAGHETTI_LOT, 0) | {"id": request["id"]}, "id_reused")
    assert count_of(db, SPAGHETTI_LOT) == 2


def test_two_people_take_the_last_item(client: TestClient, db: Connection) -> None:
    responses = send_together(client, [take(), take()])
    assert sorted(response.status_code for response in responses) == [200, 409]
    assert count_of(db, OIL_LOT) == 0


@pytest.mark.parametrize("expires_on", [None, "2027-05-01"])
def test_simultaneous_adds_create_one_lot(
    client: TestClient, db: Connection, expires_on: str | None
) -> None:
    requests = [add(location_id=FREEZER, expires_on=expires_on) for _ in range(8)]
    responses = send_together(client, requests)
    assert [response.status_code for response in responses] == [200] * 8
    (lot_id,) = {response.json()["lots"][0]["id"] for response in responses}
    assert count_of(db, UUID(lot_id)) == 8


def test_simultaneous_resends_count_once(client: TestClient, db: Connection) -> None:
    responses = send_together(client, [add(location_id=FREEZER, count=2)] * 5)
    assert sorted(response.json()["replayed"] for response in responses) == [False] + [True] * 4
    assert count_of(db, UUID(responses[0].json()["lots"][0]["id"])) == 2


def test_simultaneous_undos(client: TestClient, db: Connection) -> None:
    event = send(client, take(SPAGHETTI_LOT))["event"]
    responses = send_together(client, [undo(event), undo(event)])
    assert sorted(response.status_code for response in responses) == [200, 409]
    assert count_of(db, SPAGHETTI_LOT) == 2


@pytest.mark.parametrize(
    "request_",
    [
        take(SPAGHETTI_LOT, 2),
        take(SPAGHETTI_LOT, 1, "discard"),
        correct(SPAGHETTI_LOT, 3),
        correct(SPAGHETTI_LOT, -2),
        add(demo_id("Barilla No. 5"), PANTRY, count=4),
    ],
)
def test_undo(client: TestClient, db: Connection, request_: dict[str, Any]) -> None:
    done = send(client, request_)
    reversal = undo(done["event"])
    result = send(client, reversal)
    assert result["event"]["delta"] == -done["event"]["delta"]
    assert result["event"]["undoes"] == request_["id"]
    assert result["event"]["type"] == "undo"
    assert count_of(db, SPAGHETTI_LOT) == 2
    fail(client, undo(done["event"]), "already_undone")
    fail(client, undo(result["event"]), "cannot_undo")
    assert count_of(db, SPAGHETTI_LOT) == 2


def test_undoing_an_add_that_is_partly_gone(client: TestClient, db: Connection) -> None:
    added = send(client, add(count=3))
    lot_id = added["lots"][0]["id"]
    used = send(client, take(lot_id))
    fail(client, undo(added["event"]), "cannot_undo")
    assert count_of(db, UUID(lot_id)) == 2
    send(client, undo(used["event"]))
    assert send(client, undo(added["event"]))["lots"][0]["count"] == 0


def test_move(client: TestClient, db: Connection) -> None:
    request = move(JUICE_LOT, FREEZER, 2)
    result = send(client, request)
    assert (result["event"]["type"], result["event"]["delta"]) == ("move", 0)
    assert result["event"]["moved"] == {"count": 2, "location": "Freezer"}
    assert sorted(lot["count"] for lot in result["lots"]) == [2, 4]
    assert len({lot["expires_on"] for lot in result["lots"]}) == 1
    assert result["parent"]["count"] == 6
    assert send(client, request)["replayed"] is True
    assert count_of(db, JUICE_LOT) == 4

    # More of the same joins the lot that is there.
    again = send(client, move(JUICE_LOT, FREEZER, 1))
    assert {lot["id"] for lot in again["lots"]} == {lot["id"] for lot in result["lots"]}
    back = send(client, undo(result["event"]))["event"]
    assert back["moved"] == {"count": 2, "location": "Cellar"}
    assert count_of(db, JUICE_LOT) == 5


def test_moves_that_are_refused(client: TestClient, db: Connection) -> None:
    fail(client, move(JUICE_LOT, FREEZER, 7), "not_enough_stock")
    fail(client, move(JUICE_LOT, CELLAR, 1), "invalid_request")
    fail(client, move(JUICE_LOT, uuid4(), 1), "not_found")
    fail(client, move(uuid4(), FREEZER, 1), "not_found")
    assert count_of(db, JUICE_LOT) == 6


def test_another_expiry_date(client: TestClient, db: Connection) -> None:
    before = send(client, take(JUICE_LOT))["lots"][0]["expires_on"]
    request = date(JUICE_LOT, "2030-05-01", 2)
    result = send(client, request)
    event = result["event"]
    assert (event["type"], event["delta"], event["moved"]) == ("set_expiry", 0, None)
    assert event["dated"] == {"count": 2, "expires_on": "2030-05-01"}
    assert {lot["expires_on"]: lot["count"] for lot in result["lots"]} == {
        before: 3,
        "2030-05-01": 2,
    }
    assert {lot["location_id"] for lot in result["lots"]} == {str(CELLAR)}
    assert result["parent"]["count"] == 5
    assert send(client, request)["replayed"] is True
    assert count_of(db, JUICE_LOT) == 3

    # More with the same date joins the lot that is there.
    again = send(client, date(JUICE_LOT, "2030-05-01", 1))
    assert {lot["id"] for lot in again["lots"]} == {lot["id"] for lot in result["lots"]}
    back = send(client, undo(event))["event"]
    assert (back["type"], back["dated"]) == ("undo", {"count": 2, "expires_on": before})
    assert count_of(db, JUICE_LOT) == 4


def test_removing_the_expiry_date(client: TestClient) -> None:
    request = date(JUICE_LOT, None, 6)
    del request["expires_on"]
    result = send(client, request)
    assert result["event"]["dated"] == {"count": 6, "expires_on": None}
    undated = next(UUID(lot["id"]) for lot in result["lots"] if lot["expires_on"] is None)
    fail(client, date(undated, None, 1), "invalid_request")
    dated = send(client, date(undated, "2031-01-01", 6))
    assert dated["event"]["dated"] == {"count": 6, "expires_on": "2031-01-01"}


def test_expiry_dates_that_are_refused(client: TestClient, db: Connection) -> None:
    fail(client, date(JUICE_LOT, "2030-05-01", 7), "not_enough_stock")
    fail(client, date(uuid4(), "2030-05-01", 1), "not_found")
    assert count_of(db, JUICE_LOT) == 6


# Weights


def counts(result: dict[str, Any]) -> dict[int | None, int]:
    """How many items of each weight the changed lots hold."""
    return {lot["weight"]: lot["count"] for lot in result["lots"]}


@pytest.mark.parametrize("expires_on", [None, "2027-05-01"])
def test_lots_differ_by_weight(client: TestClient, expires_on: str | None) -> None:
    ids = set[str]()
    for weight in (500, 480, None):
        request = add(CHERRIES, FREEZER, expires_on=expires_on, weight=weight)
        first, second = send(client, request), send(client, request | {"id": str(uuid4())})
        assert counts(second) == {weight: 2}
        assert first["event"]["weight"] == weight
        assert first["event"]["weighed"] is None
        assert first["lots"][0]["id"] == second["lots"][0]["id"]
        ids.add(second["lots"][0]["id"])
    assert len(ids) == 3


def test_taking_a_weighed_item(client: TestClient, db: Connection) -> None:
    for request, delta in (
        (take(BAG_480), -1),
        (take(BAG_480, kind="discard"), -1),
        (correct(BAG_480, 2), 2),
    ):
        done = send(client, request)
        assert (done["event"]["weight"], done["event"]["delta"]) == (480, delta)
        assert counts(done) == {480: 1 + delta}
        assert (count_of(db, BAG_500), count_of(db, BAG_480)) == (1, 1 + delta)
        undone = send(client, undo(done["event"]))
        assert (undone["event"]["weight"], undone["event"]["weighed"]) == (480, None)
        assert count_of(db, BAG_480) == 1
    assert send(client, take())["event"]["weight"] is None


def test_moves_and_new_dates_keep_the_weight(client: TestClient, db: Connection) -> None:
    for request in (move(FROZEN, PANTRY, 1), date(FROZEN, "2027-05-01", 1)):
        done = send(client, request)
        assert [lot["weight"] for lot in done["lots"]] == [450, 450]
        assert (done["event"]["weight"], done["event"]["weighed"]) == (None, None)
        undone = send(client, undo(done["event"]))
        assert [lot["weight"] for lot in undone["lots"]] == [450, 450]
        assert undone["event"]["weight"] is None
        assert count_of(db, FROZEN) == 2
    # Not into the lot with another weight that is there.
    assert (count_of(db, BAG_500), count_of(db, BAG_480)) == (1, 1)


def test_another_weight(client: TestClient, db: Connection) -> None:
    request = weigh(FROZEN, 300, 1)
    result = send(client, request)
    event = result["event"]
    assert (event["type"], event["delta"], event["weight"]) == ("set_weight", 0, None)
    assert (event["moved"], event["dated"]) == (None, None)
    assert event["weighed"] == {"count": 1, "weight": 300}
    assert counts(result) == {450: 1, 300: 1}
    assert {lot["location_id"] for lot in result["lots"]} == {str(FREEZER)}
    assert result["parent"]["total"] == {"value": 1730, "unit": "g"}
    assert send(client, request) == result | {"replayed": True}
    fail(client, request | {"weight": 301}, "id_reused")
    back = send(client, undo(event))
    assert (back["event"]["type"], back["event"]["weight"]) == ("undo", None)
    assert back["event"]["weighed"] == {"count": 1, "weight": 450}
    assert count_of(db, FROZEN) == 2

    # Into the lot that has this weight already.
    joined = send(client, weigh(BAG_480, 500, 1))
    assert {lot["id"] for lot in joined["lots"]} == {str(BAG_480), str(BAG_500)}
    assert count_of(db, BAG_500) == 2


def test_adding_and_removing_a_weight(client: TestClient) -> None:
    request = weigh(FROZEN, None, 2)
    del request["weight"]
    removed = send(client, request)
    assert removed["event"]["weighed"] == {"count": 2, "weight": None}
    assert counts(removed) == {450: 0, None: 2}
    assert send(client, request | {"weight": None})["replayed"] is True
    unweighed = next(lot["id"] for lot in removed["lots"] if lot["weight"] is None)
    fail(client, weigh(unweighed, None, 1), "invalid_request")
    added = send(client, weigh(unweighed, 470, 1))
    assert added["event"]["weighed"] == {"count": 1, "weight": 470}
    back = send(client, undo(added["event"]))
    assert back["event"]["weighed"] == {"count": 1, "weight": None}


def test_weights_that_are_refused(client: TestClient, db: Connection) -> None:
    fail(client, weigh(FROZEN, 300, 3), "not_enough_stock")
    fail(client, weigh(FROZEN, 450, 1), "invalid_request")
    fail(client, weigh(uuid4(), 300, 1), "not_found")
    for weight in (0, -1, 1.5, 1_000_001):
        fail(client, weigh(FROZEN, 1, 1) | {"weight": weight}, "invalid_request")
        fail(client, add(CHERRIES, weight=weight), "invalid_request")
    assert send(client, add(CHERRIES, weight=1_000_000))["event"]["weight"] == 1_000_000
    assert count_of(db, FROZEN) == 2


def test_undoing_a_weight_of_items_that_are_gone(client: TestClient, db: Connection) -> None:
    weighed = send(client, weigh(FROZEN, 300, 1))
    target = next(lot["id"] for lot in weighed["lots"] if lot["weight"] == 300)
    send(client, take(target))
    fail(client, undo(weighed["event"]), "cannot_undo")
    assert count_of(db, FROZEN) == 1


def test_simultaneous_adds_of_one_weight(client: TestClient, db: Connection) -> None:
    requests = [add(CHERRIES, FREEZER, weight=333) for _ in range(6)]
    responses = send_together(client, requests)
    (lot_id,) = {response.json()["lots"][0]["id"] for response in responses}
    assert count_of(db, UUID(lot_id)) == 6


def test_undo_reverses_every_change_or_none(client: TestClient, db: Connection) -> None:
    moved = send(client, move(JUICE_LOT, FREEZER, 2))
    target = next(lot["id"] for lot in moved["lots"] if lot["id"] != str(JUICE_LOT))
    used = send(client, take(target))
    fail(client, undo(moved["event"]), "cannot_undo")
    assert (count_of(db, JUICE_LOT), count_of(db, UUID(target))) == (4, 1)
    send(client, undo(used["event"]))
    result = send(client, undo(moved["event"]))
    assert (result["event"]["delta"], len(result["lots"])) == (0, 2)
    assert (count_of(db, JUICE_LOT), count_of(db, UUID(target))) == (6, 0)


def test_prices_belong_to_the_event(client: TestClient, db: Connection) -> None:
    from test_receipt_store import line, read, receipt

    lines = read(client, receipt(*(line("BARILLA SPAGH.NR5", 129) for _ in range(3))))["lines"]
    prices = ({"value": 1.29, "currency": "EUR"}, {"value": 0, "currency": "CHF"}, None)
    requests = [
        add(price=price, receipt_line_id=printed["id"])
        for price, printed in zip(prices, lines, strict=True)
    ]
    responses = [client.post("/api/v1/events", json=request) for request in requests]
    assert [response.status_code for response in responses] == [200] * 3
    (lot,) = responses[-1].json()["lots"]
    assert lot["count"] == 3

    stored = select(events.c.price, events.c.currency).where(events.c.receipt_line_id.is_not(None))
    assert db.execute(stored.order_by(events.c.seq)).all() == [
        (1.29, "EUR"),
        (0, "CHF"),
        (None, None),
    ]
    again = client.post("/api/v1/events", json=requests[0]).json()
    assert again["replayed"]
    other = requests[0] | {"price": {"value": 1.19, "currency": "EUR"}}
    assert client.post("/api/v1/events", json=other).json()["error"]["code"] == "id_reused"


@pytest.mark.parametrize(
    "price",
    [
        {"value": -0.01, "currency": "EUR"},
        {"value": 1_000_001, "currency": "EUR"},
        {"value": 1, "currency": "eur"},
        {"value": 1, "currency": "€"},
        {"value": 1},
    ],
)
def test_prices_that_are_refused(client: TestClient, price: dict[str, Any]) -> None:
    assert client.post("/api/v1/events", json=add(price=price)).status_code == 422


def test_history(client: TestClient) -> None:
    used = send(client, take())["event"]
    reversal = send(client, undo(used))["event"]
    page = client.get("/api/v1/events", params={"limit": 2}).json()
    assert page["events"] == [reversal, used | {"undone_by": reversal["id"]}]
    assert page["next_before"] == used["id"]

    seen = [event["id"] for event in page["events"]]
    while page["next_before"]:
        params = {"limit": 5, "before": page["next_before"]}
        page = client.get("/api/v1/events", params=params).json()
        seen += [event["id"] for event in page["events"]]
    assert len(seen) == len(set(seen)) == 18
    unknown = client.get("/api/v1/events", params={"before": str(uuid4())})
    assert unknown.json()["error"]["code"] == "not_found"


def test_product_without_name_or_brand(client: TestClient, db: Connection) -> None:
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
    assert send(client, add(product_id))["event"]["product_name"] == "Eggs"


# Parts of an item. What is done with them is tested in `rules/tests/parts.rs`.


def pieces(value: int) -> dict[str, Any]:
    return {"value": value, "unit": "pieces"}


def grams(value: int) -> dict[str, Any]:
    return {"value": value, "unit": "g"}


def started(result: dict[str, Any]) -> UUID:
    return next(UUID(lot["id"]) for lot in result["lots"] if lot["left"] and lot["count"])


def test_taking_eggs_out_of_a_box(client: TestClient, db: Connection) -> None:
    request = take(EGGS_LOT) | {"amount": pieces(2)}
    first = send(client, request)
    event, parent = first["event"], first["parent"]
    assert (event["type"], event["delta"]) == ("use", 0)
    assert (event["amount"], event["left"]) == (pieces(2), pieces(4))
    assert (parent["count"], parent["started"]) == (1, 1)
    assert parent["total"] == pieces(4)
    assert send(client, request) == first | {"replayed": True}
    fail(client, request | {"amount": pieces(3)}, "id_reused")
    lot = started(first)
    assert count_of(db, EGGS_LOT) == 0

    broken = send(client, take(lot, kind="discard") | {"amount": pieces(1)})
    assert broken["event"]["left"] == pieces(3)
    last = send(client, take(started(broken)) | {"amount": pieces(3)})
    assert (last["event"]["delta"], last["event"]["left"]) == (-1, None)
    assert (last["parent"]["count"], last["parent"]["started"]) == (0, 0)
    # In reverse order, each puts back what it took.
    fail(client, undo(first["event"]), "cannot_undo")
    back = send(client, undo(last["event"]))["event"]
    assert (back["amount"], back["left"], back["delta"]) == (pieces(3), pieces(3), 1)
    fail(client, undo(first["event"]), "cannot_undo")
    back = send(client, undo(broken["event"]))["event"]
    assert (back["amount"], back["left"], back["delta"]) == (pieces(1), pieces(4), 0)
    full = send(client, undo(first["event"]))
    assert (full["event"]["amount"], full["event"]["left"]) == (pieces(2), None)
    assert full["parent"]["started"] == 0
    assert count_of(db, EGGS_LOT) == 1


def test_a_part_of_a_weighed_bag(client: TestClient) -> None:
    done = send(client, take(BAG_480) | {"amount": grams(200)})
    lot = next(lot for lot in done["lots"] if lot["count"])
    assert (lot["weight"], lot["left"]) == (480, grams(280))
    assert done["parent"]["total"] == grams(1680)
    use_soon = client.get("/api/v1/stock").json()["use_soon"]
    assert all(entry["left"] is None for entry in use_soon)


def test_what_is_left(client: TestClient) -> None:
    request = {
        "type": "set_left",
        "id": str(uuid4()),
        "lot_id": str(EGGS_LOT),
        "left": pieces(4),
        "count": 1,
    }
    done = send(client, request)
    assert done["event"]["measured"] == {"count": 1, "left": pieces(4)}
    assert done["parent"]["total"] == pieces(4)
    assert send(client, request)["replayed"] is True
    back = send(client, undo(done["event"]))
    assert back["event"]["measured"] == {"count": 1, "left": None}


def test_putting_in_what_is_opened(client: TestClient) -> None:
    done = send(client, add(EGGS, left=pieces(4)))
    assert (done["event"]["left"], done["lots"][0]["left"]) == (pieces(4), pieces(4))
    assert (done["parent"]["count"], done["parent"]["total"]) == (2, pieces(10))


def test_parts_that_are_refused(client: TestClient, db: Connection) -> None:
    fail(client, take(EGGS_LOT) | {"amount": pieces(7)}, "not_enough_stock")
    fail(client, take(EGGS_LOT) | {"amount": grams(1)}, "invalid_request")
    fail(client, take(EGGS_LOT) | {"amount": pieces(0)}, "invalid_request")
    fail(client, take(EGGS_LOT, 2) | {"amount": pieces(2)}, "invalid_request")
    fail(client, take(EGGS_LOT) | {"amount": {"value": 1, "unit": "items"}}, "invalid_request")
    assert count_of(db, EGGS_LOT) == 1


def test_simultaneous_parts_both_count(client: TestClient) -> None:
    requests = [take(EGGS_LOT) | {"amount": pieces(1)} for _ in range(2)]
    codes = sorted(response.status_code for response in send_together(client, requests))
    total = client.get(f"/api/v1/parents/{demo_id('Duck eggs')}").json()["parent"]["total"]
    assert (codes, total) in (([200, 200], pieces(4)), ([200, 409], pieces(5)))

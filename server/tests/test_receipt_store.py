"""Receipts through the API. The receipts are made up, in the layout of REWE."""

from collections.abc import Iterable
from typing import Any
from uuid import UUID, uuid4

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import ColumnElement, Connection, func, select
from test_events import fail, send, undo

from tinkeeper import offcopy, receipt_marks
from tinkeeper.db import transaction
from tinkeeper.demo import HOUSEHOLD_ID, PANTRY, demo_id
from tinkeeper.errors import TinkeeperError
from tinkeeper.receipt_store import price_of
from tinkeeper.schema import events, receipt_lines, receipt_links

SPAGHETTI = demo_id("Barilla No. 5")
OIL = demo_id("Monini Classico")
OIL_PARENT = demo_id("Olive oil")
A = "/api/v1/receipts"


def line(text: str, amount: int, **more: Any) -> dict[str, Any]:
    return {"id": str(uuid4()), "kind": "item", "text": text, "amount": amount} | more


def receipt(*lines: dict[str, Any], **more: Any) -> dict[str, Any]:
    values = {
        "id": str(uuid4()),
        "chain": "REWE",
        "date": "2026-12-21",
        "time": "09:15",
        "number": "4321",
        "currency": "EUR",
        "total": sum(item["amount"] + item.get("deposit", 0) for item in lines),
        "lines": list(lines),
    }
    return values | more


def read(client: TestClient, body: dict[str, Any]) -> dict[str, Any]:
    response = client.post(A, json=body)
    assert response.status_code == 200, response.text
    return response.json()


def put_in(client: TestClient, receipt_id: str, *lines: dict[str, Any]) -> Any:
    return client.post(f"{A}/{receipt_id}/put-in", json={"lines": list(lines)})


def put_line(line_id: str, product_id: UUID, count: int, **more: Any) -> dict[str, Any]:
    values = {
        "line_id": line_id,
        "event_id": str(uuid4()),
        "product_id": str(product_id),
        "location_id": str(PANTRY),
        "count": count,
    }
    return values | more


def by_text(detail: dict[str, Any], text: str) -> dict[str, Any]:
    return next(item for item in detail["lines"] if item["text"] == text)


def test_lines_are_matched_and_stored(client: TestClient) -> None:
    spaghetti = line("BARILLA SPAGH.NR5", 358, count=2, unit_price=179)
    bag = {"id": str(uuid4()), "kind": "bag", "text": "TRAGETASCHE", "amount": 25}
    detail = read(client, receipt(spaghetti, line("XYZ QQQ", 99), bag))
    assert detail["already_read"] is False
    assert detail["adds_up"] is True
    found = by_text(detail, "BARILLA SPAGH.NR5")
    assert found["level"] == "likely"
    assert found["candidates"][0]["product"]["id"] == str(SPAGHETTI)
    assert found["count"] == 2
    assert by_text(detail, "XYZ QQQ")["level"] == "unknown"
    assert by_text(detail, "TRAGETASCHE")["level"] is None
    assert client.get(f"{A}/{detail['id']}").json() == detail


def test_the_same_receipt_again_opens_the_one_read(client: TestClient) -> None:
    first = receipt(line("BARILLA SPAGH.NR5", 179))
    stored = read(client, first)
    again = read(client, first | {"id": str(uuid4())})
    assert again["id"] == stored["id"]
    assert again["already_read"] is True
    resent = read(client, first)
    assert resent["already_read"] is True
    # Without a number nothing tells two receipts apart.
    first_id = read(client, receipt(line("BARILLA SPAGH.NR5", 179), number=None))["id"]
    second = receipt(line("BARILLA SPAGH.NR5", 179), number=None)
    assert read(client, second)["id"] != first_id
    reused = receipt(*second["lines"], number="5")
    assert client.post(A, json=reused).json()["error"]["code"] == "id_reused"


def test_putting_in_adds_with_the_price_and_remembers_the_line(
    client: TestClient, db: Connection
) -> None:
    detail = read(client, receipt(line("BARILLA SPAGH.NR5", 639, count=6)))
    spaghetti = detail["lines"][0]
    request = put_line(spaghetti["id"], SPAGHETTI, 6)
    response = put_in(client, detail["id"], request)
    assert response.status_code == 200, response.text
    done = response.json()["lines"][0]
    assert (done["state"], done["event_id"], done["product_id"]) == (
        "put_in",
        request["event_id"],
        str(SPAGHETTI),
    )
    assert [c["product"]["id"] for c in done["candidates"]] == [str(SPAGHETTI)]
    event = db.execute(select(events).where(events.c.id == UUID(request["event_id"]))).one()
    assert (event.price, event.currency) == (pytest.approx(6.39 / 6), "EUR")
    assert event.receipt_line_id == UUID(spaghetti["id"])
    # Sending it again changes nothing.
    assert put_in(client, detail["id"], request).json() == response.json()
    # The next receipt with this line is sure.
    other = read(client, receipt(line("BARILLA SPAGH.NR5", 179), number="9"))
    assert other["lines"][0]["level"] == "sure"
    assert db.scalar(select(receipt_links.c.product_id)) == SPAGHETTI


def test_a_line_is_put_in_once(client: TestClient) -> None:
    detail = read(client, receipt(line("BARILLA SPAGH.NR5", 179)))
    line_id = detail["lines"][0]["id"]
    assert put_in(client, detail["id"], put_line(line_id, SPAGHETTI, 1)).status_code == 200
    again = put_in(client, detail["id"], put_line(line_id, SPAGHETTI, 1))
    assert again.json()["error"]["code"] == "line_done"


def test_undoing_the_add_opens_the_line_again(client: TestClient) -> None:
    detail = read(client, receipt(line("BARILLA SPAGH.NR5", 179)))
    request = put_line(detail["lines"][0]["id"], SPAGHETTI, 1)
    put_in(client, detail["id"], request)
    send(client, undo({"id": request["event_id"]}))
    reopened = client.get(f"{A}/{detail['id']}").json()["lines"][0]
    assert (reopened["state"], reopened["event_id"]) == (None, None)
    assert reopened["level"] == "sure", "The link stays"


def test_an_add_with_the_line_marks_it(client: TestClient) -> None:
    """As adding without a barcode does, from the line of a receipt."""
    detail = read(client, receipt(line("BANANE CHIQUITA", 246, grams=1236)))
    banana = detail["lines"][0]["id"]
    price = {"value": 2.46, "currency": "EUR"}
    add = {
        "type": "add",
        "id": str(uuid4()),
        "product_id": str(SPAGHETTI),
        "location_id": str(PANTRY),
        "count": 1,
        "price": price,
        "receipt_line_id": banana,
    }
    send(client, add)
    assert client.get(f"{A}/{detail['id']}").json()["lines"][0]["state"] == "put_in"
    fail(client, add | {"id": str(uuid4()), "receipt_line_id": str(uuid4())}, "not_found")


def test_an_add_sent_again_marks_its_line_once(client: TestClient, db: Connection) -> None:
    detail = read(client, receipt(line("BANANE CHIQUITA", 246)))
    add = by_hand(detail["lines"][0]["id"])
    first = send(client, add)
    again = send(client, add)
    assert again["replayed"] and again["event"] == first["event"]
    assert db.scalar(select(func.count()).select_from(events).where(is_add(add))) == 1
    assert client.get(f"{A}/{detail['id']}").json()["lines"][0]["event_id"] == add["id"]


def test_a_line_done_leaves_no_add_behind(client: TestClient, db: Connection) -> None:
    detail = read(client, receipt(line("BANANE CHIQUITA", 246)))
    send(client, by_hand(detail["lines"][0]["id"]))
    stock_before = client.get("/api/v1/stock").json()
    refused = by_hand(detail["lines"][0]["id"])
    fail(client, refused, "line_done")
    assert db.scalar(select(func.count()).select_from(events).where(is_add(refused))) == 0
    # Also not in the household the server keeps in memory.
    assert client.get("/api/v1/stock").json() == stock_before
    history = client.get("/api/v1/events", params={"limit": 50})
    assert history.status_code == 200
    assert refused["id"] not in str(history.json())


def by_hand(line_id: str) -> dict[str, Any]:
    return {
        "type": "add",
        "id": str(uuid4()),
        "product_id": str(SPAGHETTI),
        "location_id": str(PANTRY),
        "count": 1,
        "price": {"value": 2.46, "currency": "EUR"},
        "receipt_line_id": line_id,
    }


def is_add(add: dict[str, Any]) -> ColumnElement[bool]:
    return events.c.id == UUID(add["id"])


def test_not_food(client: TestClient) -> None:
    detail = read(client, receipt(line("DUSCHGEL", 195)))
    path = f"{A}/{detail['id']}/lines/{detail['lines'][0]['id']}/not-food"
    marked = client.post(path).json()["lines"][0]
    assert (marked["state"], marked["level"]) == ("not_food", None)
    assert client.get(A).json() == []
    assert client.delete(path).json()["lines"][0]["state"] is None
    assert [summary["open_count"] for summary in client.get(A).json()] == [1]
    assert client.post(f"{A}/{detail['id']}/lines/{uuid4()}/not-food").status_code == 404


def test_a_line_put_in_is_not_food_only_after_undoing(client: TestClient) -> None:
    detail = read(client, receipt(line("BARILLA SPAGH.NR5", 179)))
    line_id = detail["lines"][0]["id"]
    put_in(client, detail["id"], put_line(line_id, SPAGHETTI, 1))
    response = client.post(f"{A}/{detail['id']}/lines/{line_id}/not-food")
    assert response.json()["error"]["code"] == "line_done"


def test_a_new_product_from_open_food_facts(client: TestClient, db: Connection) -> None:
    detail = read(client, receipt(line("GOESS.RADL.0,00", 639, count=6, deposit=48)))
    new_id = uuid4()
    request = put_line(
        detail["lines"][0]["id"], new_id, 6, code="4006381333931", parent_id=str(OIL_PARENT)
    )
    response = put_in(client, detail["id"], request)
    assert response.status_code == 200, response.text
    product = client.get("/api/v1/barcodes/4006381333931").json()["product"]
    assert product["id"] == str(new_id)
    assert product["parent"]["id"] == str(OIL_PARENT)
    # Sent again, the product is not created twice.
    assert put_in(client, detail["id"], request).status_code == 200


def test_a_new_product_without_the_barcode_of_a_shop(
    client: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Weighed food: everything from Open Food Facts but the barcode, and the weight printed."""
    code = "2230191002240"
    row = {"code": code, "name": "Olive oil", "brands": "Chiquita", "quantity": "1 kg"}
    record = {"product_name": "Olive oil", "brands": "Chiquita", "quantity": "1 kg"}

    def search(settings: object, words: object, limit: int, weighed: bool) -> list[dict[str, Any]]:
        return [row] if weighed else []

    def find(settings: object, codes: Iterable[str]) -> dict[str, dict[str, Any]]:
        return {it: record for it in codes if it == code}

    monkeypatch.setattr(offcopy, "search", search)
    monkeypatch.setattr(offcopy, "find", find)
    detail = read(client, receipt(line("BANANE CHIQUITA", 246, grams=1236, unit_price=199)))
    [candidate] = detail["lines"][0]["candidates"]
    found = candidate["found"]
    assert (found["code"], found["without_barcode"]) == (code, True)
    assert (found["info"]["name"], found["info"]["size"]) == ("Olive oil", None)
    assert found["suggested_parent"]["id"] == str(OIL_PARENT)

    new_id = uuid4()
    request = put_line(
        detail["lines"][0]["id"], new_id, 1, code=code, parent_id=str(OIL_PARENT), weight=1236
    )
    response = put_in(client, detail["id"], request)
    assert response.status_code == 200, response.text
    assert put_in(client, detail["id"], request).status_code == 200
    shelf = client.get(f"/api/v1/parents/{OIL_PARENT}").json()["products"]
    [product] = [it for it in shelf if it["id"] == str(new_id)]
    assert product["barcodes"] == []
    assert (product["info"]["name"], product["info"]["brand"]) == ("Olive oil", "Chiquita")
    assert [(lot["count"], lot["weight"]) for lot in product["lots"]] == [(1, 1236)]
    # The next receipt finds it by the text of the line.
    again = read(client, receipt(line("BANANE CHIQUITA", 199, grams=1000), number="8"))["lines"][0]
    assert again["level"] == "sure"
    assert again["candidates"][0]["product"]["id"] == str(new_id)


def test_a_new_product_needs_its_parent() -> None:
    from pydantic import ValidationError

    from tinkeeper.models import ReceiptPutInLine

    with pytest.raises(ValidationError):
        ReceiptPutInLine.model_validate(put_line(str(uuid4()), uuid4(), 1, code="4006381333931"))


def test_prices_are_not_rounded() -> None:
    price = price_of(639, 6, "EUR")
    assert price is not None
    assert price.value * 6 == pytest.approx(6.39)
    assert price_of(0, 1, "EUR") is None


# The two functions of receipt_marks, on their own


def test_put_in_receipt_line_marks_a_line_once(client: TestClient, db: Connection) -> None:
    detail = read(client, receipt(line("BARILLA SPAGH.NR5", 179)))
    line_id = UUID(detail["lines"][0]["id"])
    household_id = HOUSEHOLD_ID
    event = send(
        client,
        {
            "type": "add",
            "id": str(uuid4()),
            "product_id": str(OIL),
            "location_id": str(PANTRY),
            "count": 1,
        },
    )["event"]
    with transaction(db):
        receipt_marks.put_in_receipt_line(db, household_id, line_id, UUID(event["id"]), OIL)
    stored = db.execute(select(receipt_lines.c.event_id).where(receipt_lines.c.id == line_id))
    assert stored.scalar_one() == UUID(event["id"])
    with pytest.raises(TinkeeperError), transaction(db):
        receipt_marks.put_in_receipt_line(db, household_id, line_id, UUID(event["id"]), OIL)
    with transaction(db):
        receipt_marks.reopen_receipt_line(db, household_id, UUID(event["id"]))
    stored = db.execute(select(receipt_lines.c.event_id).where(receipt_lines.c.id == line_id))
    assert stored.scalar_one() is None


def test_deleted_products_are_not_offered(client: TestClient) -> None:
    detail = read(client, receipt(line("BARILLA SPAGH.NR5", 179)))
    request = put_line(detail["lines"][0]["id"], SPAGHETTI, 1)
    put_in(client, detail["id"], request)
    send(client, undo({"id": request["event_id"]}))
    taken = {"type": "correct", "id": str(uuid4()), "lot_id": "", "delta": 0}
    for lot in client.get(f"/api/v1/parents/{demo_id('Spaghetti')}").json()["products"][0]["lots"]:
        taken |= {"id": str(uuid4()), "lot_id": lot["id"], "delta": -lot["count"]}
        send(client, taken)
    assert client.delete(f"/api/v1/products/{SPAGHETTI}").status_code == 204
    again = read(client, receipt(line("BARILLA SPAGH.NR5", 179), number="7"))["lines"][0]
    assert again["level"] != "sure"
    assert all(
        c["product"] is None or c["product"]["id"] != str(SPAGHETTI) for c in again["candidates"]
    )

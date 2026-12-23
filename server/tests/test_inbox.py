from collections.abc import Collection
from typing import Any
from uuid import UUID, uuid4

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import Connection, select, update
from test_events import add, assert_counts_add_up, fail, send, undo

from tinkeeper.db import transaction
from tinkeeper.demo import CELLAR, PANTRY, demo_id
from tinkeeper.models import ProductInfo
from tinkeeper.schema import barcodes, events

OIL = demo_id("Monini Classico")
UPC = "012345678905"
"""Stored as an EAN-13 code, with a zero in front."""


@pytest.fixture
def oil_code(db: Connection) -> str:
    """One scan stands for six bottles."""
    with transaction(db):
        db.execute(update(barcodes).where(barcodes.c.product_id == OIL).values(items_per_scan=6))
    return db.execute(select(barcodes.c.code).where(barcodes.c.product_id == OIL)).scalar_one()


def item(code: str, **more: Any) -> dict[str, Any]:
    return {"id": str(uuid4()), "code": code, "scans": 2} | more


def resolution(product_id: UUID = OIL, **more: Any) -> dict[str, Any]:
    request = {
        "event_id": str(uuid4()),
        "product_id": str(product_id),
        "location_id": str(PANTRY),
    }
    return request | more


def put_in(client: TestClient, request: dict[str, Any]) -> dict[str, Any]:
    response = client.post("/api/v1/inbox", json=request)
    assert response.status_code == 200, response.text
    return response.json()


def resolve(client: TestClient, item_id: str, request: dict[str, Any]) -> Any:
    return client.post(f"/api/v1/inbox/{item_id}/resolve", json=request)


def error(response: Any) -> str:
    return response.json()["error"]["code"]


def test_add_and_list(client: TestClient, monkeypatch: pytest.MonkeyPatch) -> None:
    def info(db: Connection, codes: Collection[str]) -> dict[str, ProductInfo]:
        return {code: ProductInfo(name="Oat drink") for code in codes if code == "0" + UPC}

    monkeypatch.setattr("tinkeeper.stock.stored_info", info)
    request = item(UPC, location_id=str(CELLAR), expires_on="2027-02-01")
    created = put_in(client, request)
    assert created["code"] == "0" + UPC
    assert created["info"]["name"] == "Oat drink"
    assert (created["user_name"], created["scans"]) == ("Demo", 2)
    assert put_in(client, request) == created
    assert put_in(client, request | {"code": "0" + UPC}) == created
    put_in(client, item("96385074"))
    listed = client.get("/api/v1/inbox").json()
    assert len(listed) == 2
    assert created in listed
    assert client.get("/api/v1/stock").json()["inbox_count"] == 2
    reused = client.post("/api/v1/inbox", json=request | {"scans": 3})
    assert error(reused) == "id_reused"


@pytest.mark.parametrize("code", ["123", "4000000000011", "2000000000008", "02345673"])
def test_invalid_barcodes(client: TestClient, code: str) -> None:
    assert error(client.post("/api/v1/inbox", json=item(code))) == "invalid_barcode"


def test_unknown_location(client: TestClient) -> None:
    response = client.post("/api/v1/inbox", json=item(UPC, location_id=str(uuid4())))
    assert error(response) == "not_found"


def test_resolve(client: TestClient, db: Connection, oil_code: str) -> None:
    created = put_in(client, item(oil_code))
    request = resolution()
    result = resolve(client, created["id"], request).json()
    assert (result["event"]["type"], result["event"]["delta"]) == ("add", 12)
    assert result["event"]["id"] == request["event_id"]
    assert result["lots"][0]["count"] == result["parent"]["count"] == 13
    assert client.get("/api/v1/inbox").json() == []

    again = resolve(client, created["id"], request | {"expires_on": None}).json()
    assert again == result | {"replayed": True}
    reused = resolve(client, created["id"], request | {"location_id": str(CELLAR)})
    assert error(reused) == "id_reused"
    assert error(resolve(client, created["id"], resolution())) == "already_resolved"
    assert error(client.delete(f"/api/v1/inbox/{created['id']}")) == "already_resolved"
    # Sending the item again does not bring it back.
    put_in(client, {key: created[key] for key in ("id", "code", "scans")})
    assert client.get("/api/v1/inbox").json() == []
    assert_counts_add_up(db)

    undone = send(client, undo(result["event"]))
    assert undone["parent"]["count"] == 1
    # It waits again, and can be sorted out once more.
    assert client.get("/api/v1/inbox").json() == [created]
    assert resolve(client, created["id"], resolution()).status_code == 200
    assert client.get("/api/v1/inbox").json() == []
    assert_counts_add_up(db)


def test_event_id_used_elsewhere(client: TestClient, oil_code: str) -> None:
    created = put_in(client, item(oil_code))
    request = add(OIL, PANTRY, count=12)
    send(client, request)
    response = resolve(client, created["id"], resolution(event_id=request["id"]))
    assert error(response) == "id_reused"
    done = resolution()
    assert resolve(client, created["id"], done).status_code == 200
    fail(client, request | {"id": done["event_id"]}, "id_reused")


def test_failed_resolve_changes_nothing(client: TestClient, db: Connection, oil_code: str) -> None:
    created = put_in(client, item(oil_code))
    request = resolution(demo_id("Rauch Apple juice"))
    assert error(resolve(client, created["id"], request)) == "invalid_request"
    for unknown in (resolution(uuid4()), resolution(location_id=str(uuid4()))):
        assert error(resolve(client, created["id"], unknown)) == "not_found"
    assert error(resolve(client, str(uuid4()), resolution())) == "not_found"
    assert client.get("/api/v1/inbox").json() == [created]
    db.rollback()
    stored = db.execute(select(events.c.id).where(events.c.id == UUID(request["event_id"])))
    assert stored.first() is None


def test_discard(client: TestClient, oil_code: str) -> None:
    created = put_in(client, item(oil_code))
    url = f"/api/v1/inbox/{created['id']}"
    assert [client.delete(url).status_code for _ in range(2)] == [204, 204]
    assert client.get("/api/v1/inbox").json() == []
    assert client.get("/api/v1/stock").json()["inbox_count"] == 0
    assert error(resolve(client, created["id"], resolution())) == "already_resolved"
    assert error(client.delete(f"/api/v1/inbox/{uuid4()}")) == "not_found"


def test_resolve_with_a_weight(client: TestClient, db: Connection, oil_code: str) -> None:
    created = put_in(client, item(oil_code))
    request = resolution(weight=900)
    result = resolve(client, created["id"], request).json()
    assert [(lot["count"], lot["weight"]) for lot in result["lots"]] == [(12, 900)]
    assert result["event"]["weight"] == 900
    assert resolve(client, created["id"], request).json() == result | {"replayed": True}
    assert error(resolve(client, created["id"], request | {"weight": 901})) == "id_reused"
    assert error(resolve(client, created["id"], resolution(weight=0))) == "invalid_request"
    assert_counts_add_up(db)

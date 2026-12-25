import json
import logging
from collections.abc import Callable
from datetime import date, timedelta
from pathlib import Path
from typing import Any, cast
from uuid import UUID, uuid4

import httpx2
import pytest
from conftest import CONTACT
from fastapi.testclient import TestClient
from sqlalchemy import Connection, Engine, insert, select, update

from tinkeeper import demo, openfoodfacts
from tinkeeper.app import create_app
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import open_database, transaction
from tinkeeper.demo import HOUSEHOLD_ID, demo_id
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.models import (
    Barcode,
    LookupStatus,
    ParentRef,
    ProductCreate,
    ProductInfo,
)
from tinkeeper.products import create_product, look_up
from tinkeeper.schema import parents, source_records

RECORDED = Path(__file__).parent / "openfoodfacts"
NUTELLA = "3017620422003"
SPAGHETTI = "8076800195057"
UNKNOWN = "4000000002741"
KNOWN = "4000000000044"


class Upstream:
    """Stands in for Open Food Facts, with the recorded answers."""

    def __init__(self) -> None:
        self.requests: list[str] = []
        self.down = False
        self.answers: dict[str, dict[str, Any]] = {}
        self.meanwhile: Callable[[], None] = lambda: None

    def __call__(self, request: httpx2.Request) -> httpx2.Response:
        self.requests.append(request.url.path)
        self.meanwhile()
        if self.down:
            return httpx2.Response(503)
        if request.url.host == "images.openfoodfacts.org":
            return httpx2.Response(200, content=b"\xff\xd8\xff picture")
        code = request.url.path.rpartition("/")[2]
        file = RECORDED / f"{code}.json"
        body = self.answers.get(code) or (
            json.loads(file.read_text("utf-8")) if file.exists() else {"status": 0}
        )
        return httpx2.Response(200 if body["status"] else 404, json=body)


@pytest.fixture(autouse=True)
def upstream(monkeypatch: pytest.MonkeyPatch) -> Upstream:
    upstream = Upstream()
    client = openfoodfacts.Client(httpx2.MockTransport(upstream))
    monkeypatch.setattr(openfoodfacts, "client", client)
    return upstream


def age(db: Connection, days: int) -> None:
    with transaction(db):
        db.execute(update(source_records).values(fetched_at=now() - timedelta(days=days)))


def add_parent(db: Connection, name: str) -> UUID:
    parent_id = uuid4()
    with transaction(db):
        db.execute(
            insert(parents).values(
                household_id=HOUSEHOLD_ID,
                id=parent_id,
                name=name,
                name_key=name.casefold(),
                default_location_id=demo.PANTRY,
                asks_for_expiry=False,
            )
        )
    return parent_id


def test_known(db: Connection, settings: Settings, upstream: Upstream) -> None:
    result = look_up(db, HOUSEHOLD_ID, settings, KNOWN)
    assert result.status == LookupStatus.KNOWN
    assert result.product and result.product.display_name == "Peeled tomatoes"
    assert result.info is None
    assert upstream.requests == []


def test_found_is_stored(db: Connection, settings: Settings, upstream: Upstream) -> None:
    for scanned in (NUTELLA, f"0{NUTELLA}"):
        result = look_up(db, HOUSEHOLD_ID, settings, scanned)
        assert (result.code, result.status) == (NUTELLA, LookupStatus.FOUND)
        assert result.info and result.info.name == "Nutella"
        assert result.suggested_parent is None
    assert len(upstream.requests) == 1
    stored = db.execute(select(source_records)).one()
    recorded = json.loads((RECORDED / f"{NUTELLA}.json").read_text("utf-8"))
    assert stored.payload == recorded["product"]


def test_shop_internal(db: Connection, settings: Settings, upstream: Upstream) -> None:
    assert look_up(db, HOUSEHOLD_ID, settings, "2012345678903").status == LookupStatus.SHOP_INTERNAL
    with pytest.raises(TinkeeperError) as error:
        look_up(db, HOUSEHOLD_ID, settings, "123")
    assert error.value.code == ErrorCode.INVALID_BARCODE
    assert upstream.requests == []
    assert db.execute(select(source_records)).all() == []


def test_not_found_is_asked_again_after_a_week(
    db: Connection, settings: Settings, upstream: Upstream
) -> None:
    for days, requests in ((0, 1), (6, 1), (7, 2)):
        age(db, days)
        assert look_up(db, HOUSEHOLD_ID, settings, UNKNOWN).status == LookupStatus.NOT_FOUND
        assert len(upstream.requests) == requests
    age(db, 7)
    upstream.answers[UNKNOWN] = {"status": 1, "product": {"product_name": "New"}}
    assert look_up(db, HOUSEHOLD_ID, settings, UNKNOWN).status == LookupStatus.FOUND


def test_record_without_information(db: Connection, settings: Settings, upstream: Upstream) -> None:
    upstream.answers[UNKNOWN] = {"status": 1, "product": {"code": UNKNOWN}}
    assert look_up(db, HOUSEHOLD_ID, settings, UNKNOWN).status == LookupStatus.NOT_FOUND


def test_errors_are_not_stored(db: Connection, settings: Settings, upstream: Upstream) -> None:
    upstream.down = True
    assert look_up(db, HOUSEHOLD_ID, settings, NUTELLA).status == LookupStatus.UNAVAILABLE
    assert db.execute(select(source_records)).all() == []


def test_without_a_contact_address(db: Connection, settings: Settings, upstream: Upstream) -> None:
    address, settings.openfoodfacts_contact = settings.openfoodfacts_contact, None
    for code in (NUTELLA, UNKNOWN):
        assert look_up(db, HOUSEHOLD_ID, settings, code).status == LookupStatus.UNAVAILABLE
    assert upstream.requests == []
    assert db.execute(select(source_records)).all() == []

    # As soon as there is one, everything is looked up.
    settings.openfoodfacts_contact = address
    assert look_up(db, HOUSEHOLD_ID, settings, NUTELLA).status == LookupStatus.FOUND
    assert look_up(db, HOUSEHOLD_ID, settings, UNKNOWN).status == LookupStatus.NOT_FOUND

    # What is known stays in use, also when it is old.
    settings.openfoodfacts_contact = None
    age(db, 40)
    assert look_up(db, HOUSEHOLD_ID, settings, NUTELLA).status == LookupStatus.FOUND
    assert len(upstream.requests) == 2


@pytest.mark.parametrize("contact", [None, CONTACT])
def test_log_says_once_that_the_contact_address_is_missing(
    settings: Settings, caplog: pytest.LogCaptureFixture, contact: str | None
) -> None:
    settings.openfoodfacts_contact = contact
    with caplog.at_level(logging.DEBUG):
        engine = cast(Engine, create_app(settings).state.engine)
        with engine.connect() as db:
            with transaction(db):
                demo.fill(db, date(2026, 12, 22))
            for code in (NUTELLA, NUTELLA, SPAGHETTI):
                look_up(db, HOUSEHOLD_ID, settings, code)
        engine.dispose()
    assert caplog.text.count("TINKEEPER_OPENFOODFACTS_CONTACT") == (contact is None)
    assert CONTACT not in caplog.text


def test_records_are_refreshed(db: Connection, settings: Settings, upstream: Upstream) -> None:
    look_up(db, HOUSEHOLD_ID, settings, NUTELLA)
    age(db, 29)
    look_up(db, HOUSEHOLD_ID, settings, NUTELLA)
    assert len(upstream.requests) == 1

    age(db, 30)
    upstream.answers[NUTELLA] = {"status": 1, "product": {"product_name": "Renamed"}}
    result = look_up(db, HOUSEHOLD_ID, settings, NUTELLA)
    assert result.info == ProductInfo(name="Renamed")

    # Neither a failure nor a removal upstream loses what is stored.
    age(db, 30)
    upstream.answers[NUTELLA] = {"status": 0}
    assert look_up(db, HOUSEHOLD_ID, settings, NUTELLA).info == result.info
    age(db, 30)
    upstream.down = True
    assert look_up(db, HOUSEHOLD_ID, settings, NUTELLA).info == result.info
    assert len(upstream.requests) == 4


def test_database_is_free_while_waiting(
    db: Connection, settings: Settings, upstream: Upstream
) -> None:
    """Someone else can write, and what they wrote is used."""
    engine = open_database(settings.database_path)

    def create() -> None:
        assert not db.in_transaction()
        with engine.connect() as other:
            create_product(
                other,
                HOUSEHOLD_ID,
                ProductCreate(id=uuid4(), parent_id=demo_id("Eggs"), barcode=Barcode(code=NUTELLA)),
            )

    upstream.meanwhile = create
    result = look_up(db, HOUSEHOLD_ID, settings, NUTELLA)
    engine.dispose()
    assert result.status == LookupStatus.KNOWN
    assert result.product and result.product.info.name == "Nutella"


def test_suggests_parent_by_category(db: Connection, settings: Settings) -> None:
    parent = look_up(db, HOUSEHOLD_ID, settings, SPAGHETTI).suggested_parent
    assert parent == ParentRef(id=demo_id("Spaghetti"), name="Spaghetti")


def test_suggests_parent_by_name(db: Connection, settings: Settings) -> None:
    add_parent(db, "Hazelnut spreads")
    parent_id = add_parent(db, "NUTELLA")
    parent = look_up(db, HOUSEHOLD_ID, settings, NUTELLA).suggested_parent
    assert parent and parent.id == parent_id


def test_suggests_parent_of_similar_product(
    db: Connection, settings: Settings, upstream: Upstream
) -> None:
    look_up(db, HOUSEHOLD_ID, settings, NUTELLA)
    parent_id = add_parent(db, "Breakfast")
    request = ProductCreate(id=uuid4(), parent_id=parent_id, barcode=Barcode(code=NUTELLA))
    create_product(db, HOUSEHOLD_ID, request)
    tags = json.loads((RECORDED / f"{NUTELLA}.json").read_text("utf-8"))["product"][
        "categories_tags"
    ]
    upstream.answers[UNKNOWN] = {"status": 1, "product": {"categories_tags": tags}}
    parent = look_up(db, HOUSEHOLD_ID, settings, UNKNOWN).suggested_parent
    assert parent and parent.id == parent_id

    # Two parents with such products: in doubt.
    info = look_up(db, HOUSEHOLD_ID, settings, UNKNOWN).info
    assert info
    edits = ProductInfo(categories=info.categories)
    create_product(
        db, HOUSEHOLD_ID, ProductCreate(id=uuid4(), parent_id=demo_id("Eggs"), edits=edits)
    )
    assert look_up(db, HOUSEHOLD_ID, settings, UNKNOWN).suggested_parent is None


def test_wide_category_suggests_nothing(
    db: Connection, settings: Settings, upstream: Upstream
) -> None:
    edits = ProductInfo(categories=["Beverages"])
    create_product(
        db, HOUSEHOLD_ID, ProductCreate(id=uuid4(), parent_id=demo_id("Eggs"), edits=edits)
    )
    upstream.answers[UNKNOWN] = {"status": 1, "product": {"categories_tags": ["en:beverages"]}}
    assert look_up(db, HOUSEHOLD_ID, settings, UNKNOWN).suggested_parent is None


def test_picture(client: TestClient, settings: Settings, upstream: Upstream) -> None:
    path = f"/api/v1/pictures/{NUTELLA}"
    info = client.get(f"/api/v1/barcodes/{NUTELLA}").json()["info"]
    assert info["picture"] == path
    for _ in range(2):
        response = client.get(path)
        assert response.status_code == 200
        assert response.headers["content-type"] == "image/jpeg"
        assert response.content == b"\xff\xd8\xff picture"
    assert len(upstream.requests) == 2
    assert [file.name for file in settings.pictures_dir.iterdir()] == [f"{NUTELLA}.jpg"]


def test_picture_before_the_lookup(client: TestClient, upstream: Upstream) -> None:
    """The answer must not tell whether another household has looked it up."""
    assert client.get(f"/api/v1/pictures/{NUTELLA}").status_code == 200
    assert client.get("/api/v1/pictures/2012345678903").status_code == 404
    assert len(upstream.requests) == 2


def test_picture_of_unknown_product(client: TestClient, upstream: Upstream) -> None:
    client.get(f"/api/v1/barcodes/{UNKNOWN}")
    assert client.get(f"/api/v1/pictures/{UNKNOWN}").status_code == 404
    assert client.get("/api/v1/pictures/..%2Ftinkeeper").status_code in (404, 422)
    assert len(upstream.requests) == 1

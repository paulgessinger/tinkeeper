from collections.abc import Callable
from typing import Any
from uuid import UUID, uuid4

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import Connection, func, insert, select

from tinkeeper.clock import now
from tinkeeper.db import transaction
from tinkeeper.demo import HOUSEHOLD_ID, demo_id
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.models import (
    Barcode,
    PackageLook,
    PackageShape,
    Product,
    ProductCreate,
    ProductField,
    ProductInfo,
    ProductUpdate,
    Size,
    SizeUnit,
)
from tinkeeper.openfoodfacts import SOURCE
from tinkeeper.products import add_barcode, create_product, get_products, merge, update_product
from tinkeeper.schema import product_edits, products, source_records


def test_merge() -> None:
    size = Size(value=400, unit=SizeUnit.GRAM)
    merged = merge(
        {"name": "Mine", "brand": None},
        [ProductInfo(name="Theirs", brand="Wrong"), ProductInfo(name="Last", size=size)],
    )
    assert merged == ProductInfo(name="Mine", brand=None, size=size)


def test_get_products(db: Connection) -> None:
    ids = [demo_id("Rauch Apple juice"), demo_id("Mutti Peeled tomatoes")]
    juice, tomatoes = get_products(db, HOUSEHOLD_ID, ids)
    assert (juice.display_name, juice.count) == ("Apple juice", 6)
    assert tomatoes.parent.name == "Canned tomatoes"
    assert [lot.count for lot in tomatoes.lots] == [1, 3]
    assert tomatoes.info.brand == "Mutti"


def test_unknown_product(db: Connection) -> None:
    with pytest.raises(TinkeeperError):
        get_products(db, HOUSEHOLD_ID, [uuid4()])


CODE = "3017620422003"
EGGS = demo_id("Eggs")
TOMATOES = demo_id("Mutti Peeled tomatoes")
JUICE = demo_id("Rauch Apple juice")


def request(
    product_id: UUID, code: str | None = CODE, parent_id: UUID = EGGS, name: str | None = "Mine"
) -> ProductCreate:
    return ProductCreate(
        id=product_id,
        parent_id=parent_id,
        barcode=Barcode(code=code, items_per_scan=6) if code else None,
        edits=ProductInfo(name=name),
    )


def fails(code: ErrorCode, action: Callable[[], object]) -> None:
    with pytest.raises(TinkeeperError) as error:
        action()
    assert error.value.code == code


def test_create_product(db: Connection) -> None:
    with transaction(db):
        db.execute(
            insert(source_records).values(
                source=SOURCE,
                code=CODE,
                payload={"product_name": "Theirs", "brands": "Ferrero"},
                fetched_at=now(),
            )
        )
    product = create_product(db, HOUSEHOLD_ID, request(uuid4(), code=f"0{CODE}"))
    assert product.info == ProductInfo(name="Mine", brand="Ferrero")
    assert product.edited_fields == ["name"]
    assert product.looked_up == ProductInfo(name="Theirs", brand="Ferrero")
    assert product.barcodes == [Barcode(code=CODE, items_per_scan=6)]
    assert (product.parent.id, product.count) == (EGGS, 0)


def test_name_falls_back_to_parent(db: Connection) -> None:
    product = create_product(db, HOUSEHOLD_ID, request(uuid4(), code=None, name=None))
    assert (product.info.name, product.display_name) == (None, "Eggs")
    assert product.looked_up is None


def test_create_product_again(db: Connection) -> None:
    product_id = uuid4()
    first = create_product(db, HOUSEHOLD_ID, request(product_id))
    assert create_product(db, HOUSEHOLD_ID, request(product_id, code=f"0{CODE}")) == first
    for other in (
        request(product_id, name="Other"),
        request(product_id, code=None),
        request(product_id, parent_id=demo_id("Spaghetti")),
    ):
        assert create_product(db, HOUSEHOLD_ID, other) == first
    assert get_products(db, HOUSEHOLD_ID, [product_id]) == [first]


def test_failed_create_leaves_nothing(db: Connection) -> None:
    before = db.scalar(select(func.count()).select_from(products))
    for code, bad in (
        (ErrorCode.BARCODE_TAKEN, request(uuid4(), code="4000000000044")),
        (ErrorCode.INVALID_BARCODE, request(uuid4(), code="2012345678903")),
        (ErrorCode.INVALID_BARCODE, request(uuid4(), code="123")),
        (ErrorCode.NOT_FOUND, request(uuid4(), parent_id=uuid4())),
        (
            ErrorCode.INVALID_REQUEST,
            ProductCreate(id=uuid4(), parent_id=EGGS, edits=ProductInfo(picture="/x")),
        ),
    ):
        fails(code, lambda bad=bad: create_product(db, HOUSEHOLD_ID, bad))
    assert db.scalar(select(func.count()).select_from(products)) == before


def test_update_product(db: Connection) -> None:
    change = ProductUpdate(
        parent_id=EGGS,
        edits=ProductInfo(name="New", shape=PackageShape.JAR),
        clear=[ProductField.BRAND, ProductField.CATEGORIES],
        reset=[ProductField.SIZE],
    )
    product = update_product(db, HOUSEHOLD_ID, TOMATOES, change)
    assert product.info == ProductInfo(name="New", shape=PackageShape.JAR)
    assert product.edited_fields == ["name", "brand", "categories", "shape"]
    assert product.parent.id == EGGS
    assert update_product(db, HOUSEHOLD_ID, TOMATOES, change) == product
    # A JSON null, not an SQL NULL.
    row = db.execute(
        select(product_edits).where(
            product_edits.c.product_id == TOMATOES, product_edits.c.field == "brand"
        )
    ).one()
    assert row.value is None

    product = update_product(db, HOUSEHOLD_ID, TOMATOES, ProductUpdate(reset=[ProductField.BRAND]))
    assert "brand" not in product.edited_fields
    assert product.parent.id == EGGS


def test_look(db: Connection) -> None:
    def change(**fields: Any) -> Product:
        return update_product(db, HOUSEHOLD_ID, TOMATOES, ProductUpdate(**fields))

    navy = PackageLook(drawing="tin", palette="navy")
    product = change(edits=ProductInfo(shape=PackageShape.TIN, look=navy))
    assert product.info.look == navy
    assert "look" in product.edited_fields
    assert change(edits=ProductInfo(name="New")).info.look == navy
    # Back to automatic
    product = change(reset=[ProductField.LOOK])
    assert product.info.look is None
    assert "look" not in product.edited_fields

    # Another shape does not have it, and it does not come back with the first one.
    change(edits=ProductInfo(look=navy))
    product = change(edits=ProductInfo(shape=PackageShape.BOX))
    assert product.info.look is None
    assert "look" not in product.edited_fields
    assert change(edits=ProductInfo(shape=PackageShape.TIN)).info.look is None

    # Boxes have two drawings, whose colours differ.
    ice = PackageLook(drawing="flat-box", palette="ice")
    box = ProductInfo(shape=PackageShape.BOX, look=ice)
    assert change(edits=box).info.look == ice
    for drawing, palette in (("tall-box", "ice"), ("tin", "navy"), ("box", "ice"), ("?", "?")):
        wrong = ProductInfo(look=PackageLook(drawing=drawing, palette=palette))
        assert change(edits=wrong).info.look is None


def test_look_of_a_new_product(db: Connection) -> None:
    kraft = PackageLook(drawing="other", palette="kraft")
    for look, expected in ((kraft, kraft), (PackageLook(drawing="tin", palette="navy"), None)):
        create = ProductCreate(id=uuid4(), parent_id=EGGS, edits=ProductInfo(look=look))
        product = create_product(db, HOUSEHOLD_ID, create)
        # Without a shape it is drawn as the plain package.
        assert product.info.look == expected
        assert create_product(db, HOUSEHOLD_ID, create) == product


@pytest.mark.parametrize(
    "change",
    [
        ProductUpdate(edits=ProductInfo(name="A"), clear=[ProductField.NAME]),
        ProductUpdate(edits=ProductInfo(name="A"), reset=[ProductField.NAME]),
        ProductUpdate(clear=[ProductField.NAME], reset=[ProductField.NAME]),
        ProductUpdate(edits=ProductInfo(picture="/x")),
    ],
)
def test_invalid_update(db: Connection, change: ProductUpdate) -> None:
    before = get_products(db, HOUSEHOLD_ID, [TOMATOES])
    fails(ErrorCode.INVALID_REQUEST, lambda: update_product(db, HOUSEHOLD_ID, TOMATOES, change))
    assert get_products(db, HOUSEHOLD_ID, [TOMATOES]) == before


def test_update_needs_product_and_parent(db: Connection) -> None:
    fails(ErrorCode.NOT_FOUND, lambda: update_product(db, HOUSEHOLD_ID, uuid4(), ProductUpdate()))
    change = ProductUpdate(parent_id=uuid4(), edits=ProductInfo(name="A"))
    fails(ErrorCode.NOT_FOUND, lambda: update_product(db, HOUSEHOLD_ID, TOMATOES, change))


def test_add_barcode(db: Connection) -> None:
    first = Barcode(code="4000000000044")
    for items in (1, 6, 6):
        product = add_barcode(
            db, HOUSEHOLD_ID, TOMATOES, Barcode(code=f"0{CODE}", items_per_scan=items)
        )
        assert product.barcodes == [first, Barcode(code=CODE, items_per_scan=items)]
    fails(ErrorCode.BARCODE_TAKEN, lambda: add_barcode(db, HOUSEHOLD_ID, JUICE, Barcode(code=CODE)))
    fails(
        ErrorCode.NOT_FOUND,
        lambda: add_barcode(db, HOUSEHOLD_ID, uuid4(), Barcode(code="96385074")),
    )
    fails(
        ErrorCode.INVALID_BARCODE,
        lambda: add_barcode(db, HOUSEHOLD_ID, JUICE, Barcode(code="2012345678903")),
    )


def test_infinite_size(client: TestClient) -> None:
    response = client.post(
        "/api/v1/products",
        content=f'{{"id": "{uuid4()}", "parent_id": "{EGGS}", '
        '"edits": {"size": {"value": 1e999, "unit": "g"}}}',
        headers={"Content-Type": "application/json"},
    )
    assert response.status_code == 422
    assert response.json()["error"]["code"] == "invalid_request"


@pytest.mark.parametrize(
    ("value", "status"), [(6, 200), (10_000, 200), (0.5, 422), (6.5, 422), (10_001, 422)]
)
def test_pieces_are_whole_numbers(client: TestClient, value: float, status: int) -> None:
    edits = {"size": {"value": value, "unit": "pieces"}}
    request = {"id": str(uuid4()), "parent_id": str(EGGS), "edits": edits}
    response = client.post("/api/v1/products", json=request)
    assert response.status_code == status
    if status == 200:
        assert response.json()["info"]["size"] == edits["size"]
    assert client.patch(f"/api/v1/products/{JUICE}", json={"edits": edits}).status_code == status

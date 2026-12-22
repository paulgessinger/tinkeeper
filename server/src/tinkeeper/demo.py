"""The stock shown in the mockups, for trying things out and for tests."""

from dataclasses import dataclass
from datetime import date, timedelta
from uuid import NAMESPACE_URL, UUID, uuid5

from sqlalchemy import Connection, insert

from tinkeeper import schema
from tinkeeper.auth import DEV_ISSUER
from tinkeeper.clock import now
from tinkeeper.models import AddRequest

PANTRY = UUID("7b0f0c5e-0c52-4a53-9d5b-3a6f2f8f1a01")
CELLAR = UUID("7b0f0c5e-0c52-4a53-9d5b-3a6f2f8f1a02")
FREEZER = UUID("7b0f0c5e-0c52-4a53-9d5b-3a6f2f8f1a03")


def demo_id(name: str) -> UUID:
    """The same id every time, so that tests can refer to it by name."""
    return uuid5(NAMESPACE_URL, f"tinkeeper-demo:{name}")


USER_ID = demo_id("user")


@dataclass(frozen=True)
class DemoProduct:
    parent: str
    brand: str
    name: str
    size: tuple[float, str]
    shape: str
    lots: tuple[tuple[int, UUID, int | None], ...]
    """Count, location, and days until it expires."""


MINIMUMS = {"Olive oil": 2, "Spaghetti": 4, "Canned tomatoes": 4}

PRODUCTS = (
    DemoProduct("Olive oil", "Monini", "Classico", (750, "ml"), "bottle", ((1, PANTRY, None),)),
    DemoProduct("Spaghetti", "Barilla", "No. 5", (500, "g"), "box", ((2, PANTRY, None),)),
    DemoProduct("Apple juice", "Rauch", "Apple juice", (1000, "ml"), "carton", ((6, CELLAR, 200),)),
    DemoProduct(
        "Canned tomatoes",
        "Mutti",
        "Peeled tomatoes",
        (400, "g"),
        "tin",
        ((1, PANTRY, 82), (3, CELLAR, 616)),
    ),
    DemoProduct(
        "Canned tomatoes",
        "Cirio",
        "Chopped tomatoes",
        (400, "g"),
        "tin",
        ((1, PANTRY, 24), (2, PANTRY, 343)),
    ),
    DemoProduct("Chickpeas", "Bonduelle", "Chickpeas", (400, "g"), "tin", ((5, PANTRY, 500),)),
    DemoProduct("Coconut milk", "Aroy-D", "Coconut milk", (400, "ml"), "tin", ((2, PANTRY, 11),)),
    DemoProduct("Eggs", "Coop", "Free-range eggs", (318, "g"), "tray", ((1, PANTRY, 6),)),
    DemoProduct("Tortilla wraps", "Old El Paso", "Wraps", (326, "g"), "bag", ((1, PANTRY, 2),)),
    DemoProduct("Fish fingers", "Iglo", "Fish fingers", (450, "g"), "box", ((2, FREEZER, 150),)),
)


def fill(db: Connection, today: date) -> None:
    """Call this in a transaction. Barcodes are made up, with the mockups' 4 000000 prefix."""
    created_at = now()
    db.execute(
        insert(schema.users).values(id=USER_ID, name="Demo", is_admin=False, created_at=created_at)
    )
    db.execute(insert(schema.identities).values(issuer=DEV_ISSUER, subject="demo", user_id=USER_ID))
    first_lots = {product.parent: product.lots[0] for product in reversed(PRODUCTS)}
    for name, (_, location_id, days) in first_lots.items():
        db.execute(
            insert(schema.parents).values(
                id=demo_id(name),
                name=name,
                name_key=name.casefold(),
                default_location_id=location_id,
                asks_for_expiry=days is not None,
                minimum_value=MINIMUMS.get(name),
                minimum_unit="items" if name in MINIMUMS else None,
            )
        )
    for number, product in enumerate(PRODUCTS, start=1):
        product_id = demo_id(f"{product.brand} {product.name}")
        db.execute(
            insert(schema.products).values(
                id=product_id, parent_id=demo_id(product.parent), created_at=created_at
            )
        )
        db.execute(
            insert(schema.barcodes).values(
                code=_barcode(number), product_id=product_id, position=0, items_per_scan=1
            )
        )
        edits = {
            "name": product.name,
            "brand": product.brand,
            "size": {"value": product.size[0], "unit": product.size[1]},
            "shape": product.shape,
        }
        db.execute(
            insert(schema.product_edits),
            [{"product_id": product_id, "field": f, "value": v} for f, v in edits.items()],
        )
        for index, (count, location_id, days) in enumerate(product.lots):
            expires_on = None if days is None else today + timedelta(days=days)
            lot_id = demo_id(f"lot {number} {index}")
            request = AddRequest(
                type="add",
                id=demo_id(f"event {number} {index}"),
                product_id=product_id,
                location_id=location_id,
                expires_on=expires_on,
                count=count,
            )
            db.execute(
                insert(schema.lots).values(
                    id=lot_id,
                    product_id=product_id,
                    location_id=location_id,
                    expires_on=expires_on,
                    count=count,
                )
            )
            db.execute(
                insert(schema.events).values(
                    id=request.id,
                    type="add",
                    product_id=product_id,
                    user_id=USER_ID,
                    request=request.model_dump(mode="json"),
                    created_at=created_at,
                )
            )
            db.execute(
                insert(schema.event_changes).values(event_id=request.id, lot_id=lot_id, delta=count)
            )


def _barcode(number: int) -> str:
    body = f"4000000{number:05}"
    total = sum(int(c) * (3 if i % 2 else 1) for i, c in enumerate(body))
    return f"{body}{-total % 10}"

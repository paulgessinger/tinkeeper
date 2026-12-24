"""The stock shown in the mockups, for trying things out and for tests."""

from dataclasses import dataclass
from datetime import date, timedelta
from uuid import NAMESPACE_URL, UUID, uuid5

from sqlalchemy import Connection, insert

from tinkeeper import schema
from tinkeeper.clock import now
from tinkeeper.households import DEFAULT_LOCATIONS
from tinkeeper.models import AddRequest


def demo_id(name: str) -> UUID:
    """The same id every time, so that tests can refer to it by name."""
    return uuid5(NAMESPACE_URL, f"tinkeeper-demo:{name}")


USER_ID = demo_id("user")
HOUSEHOLD_ID = demo_id("household")
HOUSEHOLD = "Demo"

PANTRY = UUID("7b0f0c5e-0c52-4a53-9d5b-3a6f2f8f1a01")
CELLAR = UUID("7b0f0c5e-0c52-4a53-9d5b-3a6f2f8f1a02")
FREEZER = UUID("7b0f0c5e-0c52-4a53-9d5b-3a6f2f8f1a03")
FRIDGE = UUID("7b0f0c5e-0c52-4a53-9d5b-3a6f2f8f1a04")


@dataclass(frozen=True)
class DemoProduct:
    parent: str
    brand: str | None
    """Without one it is loose food, which has no barcode either."""
    name: str
    size: tuple[float, str] | None
    shape: str
    lots: tuple[tuple[int, UUID, int | None], ...]
    """Count, location, and days until it expires."""
    weights: tuple[int, ...] = ()
    """Of one item, for each of the lots."""

    @property
    def id(self) -> UUID:
        return demo_id(f"{self.brand} {self.name}" if self.brand else self.name)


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
    DemoProduct(
        "Cherries",
        None,
        "Bag of cherries",
        None,
        "bag",
        ((1, PANTRY, None), (1, PANTRY, None), (2, FREEZER, None)),
        weights=(500, 480, 450),
    ),
    DemoProduct("Duck eggs", "Coop", "Duck eggs", (6, "pieces"), "tray", ((1, PANTRY, 20),)),
)


def fill(
    db: Connection, today: date, household_id: UUID = HOUSEHOLD_ID, user_id: UUID = USER_ID
) -> None:
    """Call this in a transaction. Barcodes are made up, with the mockups' 4 000000 prefix."""
    created_at = now()
    here = {"household_id": household_id}
    db.execute(
        insert(schema.households).values(id=household_id, name=HOUSEHOLD, created_at=created_at)
    )
    for location_id, name in zip((PANTRY, CELLAR, FREEZER, FRIDGE), DEFAULT_LOCATIONS, strict=True):
        db.execute(
            insert(schema.locations).values(
                **here, id=location_id, name=name, name_key=name.casefold()
            )
        )
    db.execute(
        insert(schema.users).values(
            **here,
            id=user_id,
            name="Demo",
            is_admin=False,
            is_server_admin=False,
            created_at=created_at,
        )
    )
    db.execute(insert(schema.dev_users).values(**here, name_key="demo", user_id=user_id))
    first_lots = {product.parent: product.lots[0] for product in reversed(PRODUCTS)}
    weighed = {product.parent for product in PRODUCTS if product.weights}
    for name, (_, location_id, days) in first_lots.items():
        db.execute(
            insert(schema.parents).values(
                **here,
                id=demo_id(name),
                name=name,
                name_key=name.casefold(),
                default_location_id=location_id,
                asks_for_expiry=days is not None,
                asks_for_weight=name in weighed,
                minimum_value=MINIMUMS.get(name),
                minimum_unit="items" if name in MINIMUMS else None,
            )
        )
    for number, product in enumerate(PRODUCTS, start=1):
        product_id = product.id
        db.execute(
            insert(schema.products).values(
                **here, id=product_id, parent_id=demo_id(product.parent), created_at=created_at
            )
        )
        edits: dict[str, object] = {"name": product.name, "shape": product.shape}
        if product.brand:
            edits["brand"] = product.brand
            db.execute(
                insert(schema.barcodes).values(
                    **here,
                    code=_barcode(number),
                    product_id=product_id,
                    position=0,
                    items_per_scan=1,
                )
            )
        if product.size:
            edits["size"] = {"value": product.size[0], "unit": product.size[1]}
        db.execute(
            insert(schema.product_edits),
            [here | {"product_id": product_id, "field": f, "value": v} for f, v in edits.items()],
        )
        for index, (count, location_id, days) in enumerate(product.lots):
            expires_on = None if days is None else today + timedelta(days=days)
            weight = product.weights[index] if product.weights else None
            lot_id = demo_lot(number, index, today)
            request = AddRequest(
                type="add",
                id=demo_id(f"event {number} {index}"),
                product_id=product_id,
                location_id=location_id,
                expires_on=expires_on,
                weight=weight,
                count=count,
            )
            db.execute(
                insert(schema.lots).values(
                    **here,
                    id=lot_id,
                    product_id=product_id,
                    location_id=location_id,
                    expires_on=expires_on,
                    weight=weight or 0,
                    count=count,
                )
            )
            db.execute(
                insert(schema.events).values(
                    **here,
                    id=request.id,
                    type="add",
                    product_id=product_id,
                    user_id=user_id,
                    request=request.model_dump(mode="json"),
                    created_at=created_at,
                )
            )
            db.execute(
                insert(schema.event_changes).values(
                    **here, event_id=request.id, lot_id=lot_id, delta=count
                )
            )


def demo_lot(number: int, index: int, today: date) -> UUID:
    """The id of a lot of the product with this number, counted from 1."""
    product = PRODUCTS[number - 1]
    _, location_id, days = product.lots[index]
    return schema.id_of_lot(
        product.id,
        location_id,
        None if days is None else today + timedelta(days=days),
        product.weights[index] if product.weights else None,
    )


def _barcode(number: int) -> str:
    body = f"4000000{number:05}"
    total = sum(int(c) * (3 if i % 2 else 1) for i, c in enumerate(body))
    return f"{body}{-total % 10}"

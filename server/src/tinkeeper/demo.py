"""The stock shown in the mockups, for trying things out and for tests."""

import json
import sqlite3
from dataclasses import dataclass
from datetime import date, timedelta
from uuid import NAMESPACE_URL, uuid5

from tinkeeper.clock import now

PANTRY = "7b0f0c5e-0c52-4a53-9d5b-3a6f2f8f1a01"
CELLAR = "7b0f0c5e-0c52-4a53-9d5b-3a6f2f8f1a02"
FREEZER = "7b0f0c5e-0c52-4a53-9d5b-3a6f2f8f1a03"


def demo_id(name: str) -> str:
    """The same id every time, so that tests can refer to it by name."""
    return str(uuid5(NAMESPACE_URL, f"tinkeeper-demo:{name}"))


USER_ID = demo_id("user")


@dataclass(frozen=True)
class DemoProduct:
    parent: str
    brand: str
    name: str
    size: tuple[float, str]
    shape: str
    lots: tuple[tuple[int, str, int | None], ...]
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


def fill(db: sqlite3.Connection, today: date) -> None:
    """Call this in a transaction. Barcodes are made up, with the mockups' 4 000000 prefix."""
    created_at = now().isoformat()
    db.execute("INSERT INTO users VALUES (?, 'Demo', 0, ?)", (USER_ID, created_at))
    for number, product in enumerate(PRODUCTS, start=1):
        parent_id = demo_id(product.parent)
        minimum = MINIMUMS.get(product.parent)
        db.execute(
            "INSERT OR IGNORE INTO parents VALUES (?, ?, ?, ?, ?, ?, ?)",
            (
                parent_id,
                product.parent,
                product.parent.casefold(),
                product.lots[0][1],
                product.lots[0][2] is not None,
                minimum,
                "items" if minimum else None,
            ),
        )
        product_id = demo_id(f"{product.brand} {product.name}")
        db.execute("INSERT INTO products VALUES (?, ?, ?)", (product_id, parent_id, created_at))
        db.execute("INSERT INTO barcodes VALUES (?, ?, 0, 1)", (_barcode(number), product_id))
        edits = {
            "name": product.name,
            "brand": product.brand,
            "size": {"value": product.size[0], "unit": product.size[1]},
            "shape": product.shape,
        }
        db.executemany(
            "INSERT INTO product_edits VALUES (?, ?, ?)",
            [(product_id, field, json.dumps(value)) for field, value in edits.items()],
        )
        for index, (count, location_id, days) in enumerate(product.lots):
            expires_on = None if days is None else (today + timedelta(days=days)).isoformat()
            lot_id = demo_id(f"lot {number} {index}")
            event_id = demo_id(f"event {number} {index}")
            request = {
                "type": "add",
                "id": event_id,
                "product_id": product_id,
                "location_id": location_id,
                "expires_on": expires_on,
                "count": count,
            }
            db.execute(
                "INSERT INTO lots VALUES (?, ?, ?, ?, ?)",
                (lot_id, product_id, location_id, expires_on, count),
            )
            db.execute(
                """INSERT INTO events (id, type, product_id, user_id, request, created_at)
                   VALUES (?, 'add', ?, ?, ?, ?)""",
                (event_id, product_id, USER_ID, json.dumps(request), created_at),
            )
            db.execute("INSERT INTO event_changes VALUES (?, ?, ?)", (event_id, lot_id, count))


def _barcode(number: int) -> str:
    body = f"4000000{number:05}"
    total = sum(int(c) * (3 if i % 2 else 1) for i, c in enumerate(body))
    return f"{body}{-total % 10}"

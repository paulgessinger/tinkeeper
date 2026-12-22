"""How the web pages show dates, sizes, changes and packages."""

from collections.abc import Iterable, Sequence
from dataclasses import dataclass
from datetime import date
from uuid import UUID

from tinkeeper.clock import local, today
from tinkeeper.models import (
    Event,
    EventType,
    Minimum,
    MinimumUnit,
    Moved,
    Package,
    PackageShape,
    ParentSummary,
    Product,
    Size,
    SizeUnit,
)

# Width and height of the drawings in templates/packages.html.
DRAWING_SIZES = {
    "tin": (18, 24),
    "jar": (20, 25),
    "bottle": (15, 42),
    "carton": (17, 38),
    "box": (12, 42),
    "flat-box": (34, 23),
    "bag": (34, 34),
    "tub": (26, 18),
    "tube": (14, 38),
    "tray": (44, 22),
    "can": (14, 28),
    "pouch": (24, 32),
    "shaker": (12, 30),
    "punnet": (30, 20),
    "bar": (36, 12),
    "loaf": (36, 22),
    "wedge": (30, 18),
    "net": (26, 30),
    "block": (34, 18),
    "pack": (32, 28),
    "cone": (18, 38),
    "jug": (26, 36),
    "bunch": (31, 26),
    "fruit": (21, 24),
    "head": (30, 24),
    "clamshell": (36, 24),
    "sausage": (42, 14),
    "wine": (12, 44),
    "beer": (14, 31),
    "crate": (36, 30),
    "multipack": (40, 20),
    "portion": (16, 13),
    "foil": (40, 18),
    "babyjar": (18, 17),
    "bucket": (28, 30),
    "sack": (30, 40),
    "cup": (22, 32),
    "canister": (16, 40),
    "squeeze": (18, 36),
    "oiltin": (22, 34),
    "juicebox": (18, 30),
    "jerrycan": (28, 40),
    "other": (20, 26),
}
# Classes in the style sheet. The same as in the app's PackageArt.swift, so that a product
# looks the same in both.
PALETTES = {
    "tin": ["teal", "tomato", "plum", "amber", "navy", "basil"],
    "jar": ["apricot", "honey", "berry", "olive"],
    "bottle": ["wine", "bottle-green", "amber-glass", "sea-glass"],
    "carton": ["apple", "milk", "orange", "blush"],
    "box": ["pasta", "brick", "forest", "ochre"],
    "flat-box": ["brick", "forest", "ice", "ochre"],
    "bag": ["wrap", "coffee", "pea", "frost"],
    "tub": ["cream", "mint", "blush", "milk"],
    "tube": ["paste", "mustard", "mint", "milk"],
    "tray": ["dark-eggs", "eggs", "blue-eggs"],
    "can": ["cola", "lemon", "energy", "sparkle"],
    "pouch": ["soup", "rice", "baby", "lentil"],
    "shaker": ["salt", "pepper", "paprika", "herbs"],
    "punnet": ["strawberry", "blueberry", "raspberry", "cherry-tomato"],
    "bar": ["milk-chocolate", "dark-chocolate", "butter", "nut"],
    "loaf": ["wheat", "rye", "white-bread", "seeded"],
    "wedge": ["gouda", "emmental", "blue-cheese", "cheddar"],
    "net": ["onion", "potato", "lemon-net", "red-onion"],
    "block": ["tofu", "smoked-tofu", "feta", "young-gouda"],
    "pack": ["ham", "salami-slices", "turkey", "cheese-slices"],
    "cone": ["vanilla-cone", "chocolate-cone", "strawberry-cone", "pistachio-cone"],
    "jug": ["whole-milk", "low-fat-milk", "skimmed-milk", "buttermilk"],
    "bunch": ["banana", "plantain", "red-banana", "parsley"],
    "fruit": ["red-apple", "green-apple", "fruit-lemon", "avocado"],
    "head": ["lettuce", "cabbage", "red-cabbage", "cauliflower"],
    "clamshell": ["baby-spinach", "mushroom", "rocket", "radicchio"],
    "sausage": ["salami", "chorizo", "fuet", "cervelat"],
    "wine": ["bordeaux", "riesling", "rose-wine", "chardonnay"],
    "beer": ["lager", "pilsner", "ale", "stout"],
    "crate": ["ale-crate", "lager-crate", "pils-crate", "water-crate"],
    "multipack": [
        "multipack-strawberry",
        "multipack-vanilla",
        "multipack-blueberry",
        "multipack-peach",
    ],
    "portion": ["portion-butter", "portion-jam", "portion-honey", "portion-stock"],
    "foil": ["foil-lasagne", "foil-curry", "foil-greens", "foil-noodles"],
    "babyjar": ["babyjar-carrot", "babyjar-pea", "babyjar-banana", "babyjar-plum"],
    "bucket": ["bucket-yoghurt", "sauerkraut", "quark", "bucket-pickle"],
    "sack": ["sack-flour", "sack-rice", "sack-potato", "sack-sugar"],
    "cup": ["noodle-chicken", "noodle-beef", "noodle-shrimp", "noodle-vegetable"],
    "canister": ["crisps-original", "crisps-onion", "oats", "cocoa"],
    "squeeze": ["ketchup", "mayonnaise", "squeeze-honey", "squeeze-mustard"],
    "oiltin": ["olive-tin", "sunflower-tin", "syrup-tin", "chili-oil-tin"],
    "juicebox": ["juice-apple", "juice-orange", "juice-berry", "juice-cream"],
    "jerrycan": ["still-water", "sparkling-water", "frying-oil", "jerrycan-vinegar"],
    "other": ["kraft", "sage", "slate", "clay"],
}
GAP = 3
SHELF_WIDTH = 150
"""Seven tins, as in the mockup. Leaves room for the name on a phone."""


@dataclass(frozen=True)
class Drawing:
    symbol: str
    width: int
    height: int
    colour: str | None
    """None for the outline of a missing item."""


def draw(package: Package) -> Drawing:
    look = stable_hash(package.product_id)
    symbol = _symbol(package.shape, package.product_id)
    palette = PALETTES[symbol]
    return Drawing(symbol, *DRAWING_SIZES[symbol], palette[look % len(palette)])


def _symbol(shape: PackageShape, product_id: UUID) -> str:
    if shape == PackageShape.BOX and stable_hash(product_id) >> 35 & 1:
        return "flat-box"
    return shape.value


def stable_hash(product_id: UUID) -> int:
    """FNV-1a, as in the app."""
    result = 0xCBF29CE484222325
    for byte in product_id.bytes:
        result = (result ^ byte) * 0x100000001B3 % 2**64
    return result


def shelf(parent: ParentSummary) -> list[Drawing]:
    """What stands on the shelf, then what is missing, as far as there is room."""
    result: list[Drawing] = []
    room = SHELF_WIDTH + GAP

    def put(drawing: Drawing, count: int) -> None:
        nonlocal room
        fitting = min(count, room // (drawing.width + GAP))
        room -= fitting * (drawing.width + GAP)
        result.extend([drawing] * fitting)

    for package in parent.packages:
        put(draw(package), package.count)
    if missing := parent.missing:
        symbol = _symbol(missing.shape, missing.product_id)
        put(Drawing(symbol, *DRAWING_SIZES[symbol], None), missing.count)
    return result


def day(value: date) -> str:
    """For days that are near: "Thu 24 Dec"."""
    return f"{value:%a} {value.day} {value:%b}"


def past_day(value: date) -> str:
    return day(value) if value.year == today().year else f"{day(value)} {value.year}"


def full_date(value: date) -> str:
    return f"{value.day} {value:%b} {value.year}"


def size(value: Size) -> str:
    units = {SizeUnit.GRAM: ("g", "kg"), SizeUnit.MILLILITRE: ("ml", "l")}
    small, large = units[value.unit]
    number, unit = (value.value / 1000, large) if value.value >= 1000 else (value.value, small)
    return f"{number:.3f}".rstrip("0").rstrip(".") + f" {unit}"


def minimum(value: Minimum) -> str:
    """A plain number means items."""
    if value.unit == MinimumUnit.ITEMS:
        return f"{value.value:.0f}"
    return size(Size(value=value.value, unit=SizeUnit(value.unit.value)))


def total_size(products: Iterable[Product]) -> Size | None:
    """Only if the size of everything in stock is known and of the same kind."""
    stocked = [product for product in products if product.count]
    sizes = [(product.info.size, product.count) for product in stocked]
    units = {found.unit if found else None for found, _ in sizes}
    if len(units) != 1 or (unit := units.pop()) is None:
        return None
    return Size(value=sum(found.value * count for found, count in sizes if found), unit=unit)


def describe(event: Event) -> tuple[str, str]:
    """What to write before and after the name of the product."""
    count = abs(event.delta)
    match event.type:
        case EventType.ADD:
            return f"Put in {count}", ""
        case EventType.USE:
            return f"Used {count}", ""
        case EventType.DISCARD:
            return f"Threw away {count}", ""
        case EventType.MOVE:
            return (
                (f"Moved {event.moved.count}", _to(event.moved)) if event.moved else ("Moved", "")
            )
        case EventType.CORRECT:
            return "Corrected", f"by {'+' if event.delta > 0 else '−'}{count}"
        case EventType.UNDO:
            if event.moved:
                return f"Moved {event.moved.count}", f"back {_to(event.moved)}"
            return f"Undid a change: {count}", "back in" if event.delta > 0 else "out again"


def _to(moved: Moved) -> str:
    return f"to {moved.location}"


def by_day(events: Sequence[Event]) -> list[tuple[date, list[Event]]]:
    """In the same order, which is newest first."""
    result: list[tuple[date, list[Event]]] = []
    for event in events:
        when = local(event.created_at).date()
        if not result or result[-1][0] != when:
            result.append((when, []))
        result[-1][1].append(event)
    return result

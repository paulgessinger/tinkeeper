"""How the web pages show dates, sizes, changes and packages."""

import math
from collections.abc import Sequence
from dataclasses import dataclass
from datetime import date
from uuid import UUID

from tinkeeper.clock import local, today
from tinkeeper.models import (
    Dated,
    Event,
    EventType,
    Lot,
    Measured,
    Minimum,
    MinimumUnit,
    Moved,
    Package,
    PackageLook,
    PackageShape,
    ParentSummary,
    Part,
    Product,
    Size,
    SizeUnit,
    Weighed,
)
from tinkeeper.packages import PACKAGES, drawings_of, fits, looks_of

GAP = 3
SHELF_WIDTH = 150
"""Seven tins, as in the mockup. Leaves room for the name on a phone."""

SHAPE_NAMES = {
    PackageShape.BABYJAR: "Baby jar",
    PackageShape.BAGINBOX: "Bag-in-box",
    PackageShape.CLIPJAR: "Clip jar",
    PackageShape.DASHER: "Sauce bottle",
    PackageShape.FILMTRAY: "Wrapped tray",
    PackageShape.FLATTIN: "Flat tin",
    PackageShape.HERBPOT: "Herb pot",
    PackageShape.JUICEBOX: "Juice box",
    PackageShape.MILL: "Grinder",
    PackageShape.OILTIN: "Oil tin",
    PackageShape.PARCEL: "Deli wrap",
    PackageShape.POPSICLE: "Ice bar",
    PackageShape.SIXPACK: "Six-pack",
    PackageShape.SODA_GLASS: "Glass soda",
    PackageShape.SPOUT: "Spout pouch",
    PackageShape.VACUUM: "Vacuum pack",
    PackageShape.VEG: "Vegetable",
    PackageShape.WHEEL: "Cheese wheel",
    PackageShape.ZIPBAG: "Freezer bag",
}
"""Those that are not simply what they are called in the API. The same words as in the app."""


@dataclass(frozen=True)
class Drawing:
    symbol: str
    """The name of a shape in ``PACKAGES``."""
    width: int
    height: int
    colour: str | None
    """None for the outline of a missing item."""


def draw(package: Package) -> Drawing:
    symbol = _symbol(package)
    if package.look and fits(package.look, package.shape):
        return Drawing(symbol, *_drawing_size(symbol), package.look.palette)
    palettes = PACKAGES["shapes"][symbol]["palettes"]
    colour = palettes[stable_hash(package.product_id) % len(palettes)]
    return Drawing(symbol, *_drawing_size(symbol), colour)


def one(product: Product) -> Package:
    shape = product.info.shape or PackageShape.OTHER
    return Package(product_id=product.id, shape=shape, look=product.info.look, count=1)


@dataclass(frozen=True)
class ShapeChoice:
    shape: PackageShape
    drawing: Drawing
    """In the chosen colours, if it has them."""
    automatic: Drawing
    looks: list[tuple[str, Drawing]]
    """See ``look_value``."""


AUTOMATIC = "auto"
"""In place of a ``look_value``: the id of the product decides."""


def look_value(look: PackageLook) -> str:
    """As the forms send it."""
    return f"{look.drawing}/{look.palette}"


def shape_choices(product_id: UUID, chosen: PackageLook | None) -> list[ShapeChoice]:
    """Every shape, and the colours it can have for this product."""

    def drawn(shape: PackageShape, look: PackageLook | None) -> Drawing:
        return draw(Package(product_id=product_id, shape=shape, look=look, count=1))

    return [
        ShapeChoice(
            shape,
            drawn(shape, chosen if chosen and fits(chosen, shape) else None),
            drawn(shape, None),
            [(look_value(look), drawn(shape, look)) for look in looks_of(shape)],
        )
        for shape in PackageShape
    ]


def shape_name(shape: PackageShape) -> str:
    return SHAPE_NAMES.get(shape) or shape.value.capitalize()


def _symbol(package: Package) -> str:
    if package.look and fits(package.look, package.shape):
        return package.look.drawing
    drawings = drawings_of(package.shape)
    return drawings[(stable_hash(package.product_id) >> 35) % len(drawings)]


def _drawing_size(symbol: str) -> tuple[int, int]:
    shape = PACKAGES["shapes"][symbol]
    return shape["width"], shape["height"]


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
        symbol = _symbol(missing)
        put(Drawing(symbol, *_drawing_size(symbol), None), missing.count)
    return result


def day(value: date) -> str:
    """For days that are near: "Thu 24 Dec"."""
    return f"{value:%a} {value.day} {value:%b}"


def past_day(value: date) -> str:
    return day(value) if value.year == today().year else f"{day(value)} {value.year}"


def full_date(value: date) -> str:
    return f"{value.day} {value:%b} {value.year}"


def size(value: Size) -> str:
    if value.unit == SizeUnit.PIECES:
        return f"{value.value:.0f} {'piece' if value.value == 1 else 'pieces'}"
    units = {SizeUnit.GRAM: ("g", "kg"), SizeUnit.MILLILITRE: ("ml", "l")}
    small, large = units[value.unit]
    number, unit = (value.value / 1000, large) if value.value >= 1000 else (value.value, small)
    return f"{number:.3f}".rstrip("0").rstrip(".") + f" {unit}"


def minimum(value: Minimum) -> str:
    """A plain number means items."""
    if value.unit == MinimumUnit.ITEMS:
        return f"{value.value:.0f}"
    return size(Size(value=value.value, unit=SizeUnit(value.unit.value)))


def weight(grams: int) -> str:
    return size(Size(value=grams, unit=SizeUnit.GRAM))


def part(value: Part) -> str:
    return size(Size(value=value.value, unit=value.unit))


def full(lot: Lot, of_product: Size | None) -> Part | None:
    """What one item holds that nothing was taken out of. The rules do the same."""
    if lot.weight is not None:
        return Part(value=lot.weight, unit=SizeUnit.GRAM)
    return full_size(of_product)


def full_size(of_product: Size | None) -> Part | None:
    if of_product is None or not 1 <= (value := math.floor(of_product.value + 0.5)) <= 10_000_000:
        return None
    return Part(value=value, unit=of_product.unit)


def held(lot: Lot, of_product: Size | None) -> Part | None:
    """What is in one item now. None if nobody knows."""
    return lot.left or full(lot, of_product)


def asks_how_much(lot: Lot, product: Product, parent: ParentSummary) -> bool:
    """Not for the last piece, which is all of it."""
    now = held(lot, product.info.size)
    return parent.asks_for_amount and now is not None and now.value > 1


def left(lot: Lot, of_product: Size | None) -> str | None:
    """Such as "4 of 6 pieces left". None if nothing was taken out of it."""
    if lot.left is None:
        return None
    whole = full(lot, of_product)
    if whole is None or whole.unit != lot.left.unit or whole.value <= lot.left.value:
        return f"{part(lot.left)} left"
    if whole.unit == SizeUnit.PIECES:
        return f"{lot.left.value} of {part(whole)} left"
    return f"{part(lot.left)} of {part(whole)} left"


def shows_total(parent: ParentSummary) -> bool:
    """In the list, where the number of items alone would say too little."""
    if parent.total is None:
        return False
    asks = parent.asks_for_weight or parent.asks_for_amount
    return asks or parent.started > 0 or parent.total.unit == SizeUnit.PIECES


def describe(event: Event) -> tuple[str, str]:
    """What to write before and after the name of the product."""
    if event.amount is not None:
        return _describe_part(event, event.amount)
    before, after = _describe(event)
    if event.left is not None:
        return before, f"({part(event.left)} left in it) {after}".rstrip()
    if event.weight is not None:
        each = " each" if abs(event.delta) > 1 else ""
        after = f"({weight(event.weight)}{each}) {after}".rstrip()
    return before, after


def _describe_part(event: Event, amount: Part) -> tuple[str, str]:
    rest = f"({part(event.left)} left)" if event.left else ""
    if event.type == EventType.UNDO:
        return f"Put {part(amount)} back into", rest or "(full again)"
    the = "" if event.left else "the last "
    done = "Threw away" if event.type == EventType.DISCARD else "Used"
    return f"{done} {the}{part(amount)} of", rest


def _describe(event: Event) -> tuple[str, str]:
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
        case EventType.SET_EXPIRY:
            return _dated(event.dated) if event.dated else ("Changed the date of", "")
        case EventType.SET_WEIGHT:
            return _weighed(event.weighed) if event.weighed else ("Changed the weight of", "")
        case EventType.SET_LEFT:
            return _measured(event.measured) if event.measured else ("Changed what is left in", "")
        case EventType.CORRECT:
            return "Corrected", f"by {'+' if event.delta > 0 else '−'}{count}"
        case EventType.UNDO:
            if event.moved:
                return f"Moved {event.moved.count}", f"back {_to(event.moved)}"
            if event.dated:
                return _dated(event.dated, again=True)
            if event.weighed:
                return _weighed(event.weighed, again=True)
            if event.measured:
                return _measured(event.measured, again=True)
            if event.delta == 0:
                return "Undid a change to", ""
            return f"Undid a change: {count}", "back in" if event.delta > 0 else "out again"


def _dated(dated: Dated, again: bool = False) -> tuple[str, str]:
    if dated.expires_on is None:
        return f"Removed the date of {dated.count}", "again" if again else ""
    to = "back to" if again else "to"
    return f"Set the date of {dated.count}", f"{to} {full_date(dated.expires_on)}"


def _weighed(weighed: Weighed, again: bool = False) -> tuple[str, str]:
    if weighed.weight is None:
        return f"Removed the weight of {weighed.count}", "again" if again else ""
    to = "back to" if again else "to"
    each = " each" if weighed.count > 1 else ""
    return f"Changed the weight of {weighed.count}", f"{to} {weight(weighed.weight)}{each}"


def _measured(measured: Measured, again: bool = False) -> tuple[str, str]:
    to = "back to" if again else "to"
    each = " each" if measured.count > 1 else ""
    value = "full" if measured.left is None else part(measured.left)
    return f"Changed what is left in {measured.count}", f"{to} {value}{each}"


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

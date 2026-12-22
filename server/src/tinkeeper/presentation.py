"""How the web pages show dates, sizes, changes and packages."""

from collections.abc import Iterable, Sequence
from dataclasses import dataclass
from datetime import date, datetime

from tinkeeper.clock import now
from tinkeeper.models import (
    Event,
    EventType,
    Package,
    PackageShape,
    ParentSummary,
    Product,
    Size,
    SizeUnit,
)

# Width and height of the drawings in templates/packages.html.
DRAWING_SIZES = {
    PackageShape.TIN: (18, 24),
    PackageShape.JAR: (20, 25),
    PackageShape.BOTTLE: (15, 42),
    PackageShape.CARTON: (17, 38),
    PackageShape.BOX: (12, 42),
    PackageShape.BAG: (34, 34),
    PackageShape.TUB: (26, 18),
    PackageShape.TUBE: (14, 38),
    PackageShape.TRAY: (44, 22),
    PackageShape.OTHER: (20, 26),
}
GAP = 3
SHELF_WIDTH = 150
"""Seven tins, as in the mockup. Leaves room for the name on a phone."""
COLOURS = 8
"""Of the classes ``colour-0`` and so on in the style sheet."""


@dataclass(frozen=True)
class Drawing:
    shape: PackageShape
    width: int
    height: int
    colour: int | None
    """None for the outline of a missing item."""


def draw(package: Package) -> Drawing:
    width, height = DRAWING_SIZES[package.shape]
    return Drawing(package.shape, width, height, package.product_id.int % COLOURS)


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
    if parent.minimum is not None and parent.count < parent.minimum:
        shape = parent.packages[-1].shape if parent.packages else PackageShape.OTHER
        put(Drawing(shape, *DRAWING_SIZES[shape], None), parent.minimum - parent.count)
    return result


def local(time: datetime) -> datetime:
    """In the time zone of the server, set with ``TZ``. The browser's is not known."""
    return time.astimezone()


def today() -> date:
    return local(now()).date()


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
            return "Moved", ""
        case EventType.CORRECT:
            return "Corrected", f"by {'+' if event.delta > 0 else '−'}{count}"
        case EventType.UNDO:
            if event.delta == 0:
                return "Undid a move of", ""
            return f"Undid a change: {count}", "back in" if event.delta > 0 else "out again"


def by_day(events: Sequence[Event]) -> list[tuple[date, list[Event]]]:
    """In the same order, which is newest first."""
    result: list[tuple[date, list[Event]]] = []
    for event in events:
        when = local(event.created_at).date()
        if not result or result[-1][0] != when:
            result.append((when, []))
        result[-1][1].append(event)
    return result

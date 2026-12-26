"""What people type into the forms of the web pages.

A draft holds plain text, so that a form with a mistake can be shown again as it was typed. Its
methods turn it into a request, or raise a ``TinkeeperError`` that says what to correct.
"""

from collections.abc import Collection
from typing import Any, Self
from uuid import UUID

from pydantic import BaseModel, TypeAdapter, ValidationError

from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.models import (
    AddRequest,
    Count,
    ExpiryDate,
    Minimum,
    MinimumUnit,
    PackageLook,
    PackageShape,
    ParentCreate,
    ParentSummary,
    ParentUpdate,
    Part,
    ProductField,
    ProductInfo,
    ProductUpdate,
    Size,
    SizeUnit,
    Weight,
)
from tinkeeper.packages import fits
from tinkeeper.presentation import AUTOMATIC, look_value
from tinkeeper.routes.pages import clean_name

UNITS: dict[str, tuple[float, SizeUnit]] = {
    "g": (1, SizeUnit.GRAM),
    "kg": (1000, SizeUnit.GRAM),
    "ml": (1, SizeUnit.MILLILITRE),
    "l": (1000, SizeUnit.MILLILITRE),
    "pieces": (1, SizeUnit.PIECES),
}
"""What people choose from, as a factor and the unit that is stored."""

_uuid: TypeAdapter[UUID] = TypeAdapter(UUID)
_count: TypeAdapter[int] = TypeAdapter(Count)
_weight: TypeAdapter[int] = TypeAdapter(Weight)
_date: TypeAdapter[Any] = TypeAdapter(ExpiryDate)


def wrong(message: str) -> TinkeeperError:
    return TinkeeperError(ErrorCode.INVALID_REQUEST, message)


def _read[T](adapter: TypeAdapter[T], typed: str, message: str) -> T:
    try:
        return adapter.validate_python(typed.strip())
    except ValidationError:
        raise wrong(message) from None


def read_count(typed: str, what: str = "how many") -> int:
    return _read(_count, typed, f"Enter {what}, as a whole number from 1 to 10000.")


def read_location(typed: str) -> UUID:
    return _read(_uuid, typed, "Choose a location.")


def read_date(typed: str) -> Any:
    """Empty is no date."""
    message = "Enter the expiry date with day, month and year."
    return _read(_date, typed, message) if typed.strip() else None


def read_weight(typed: str) -> int | None:
    """Empty is not weighed."""
    message = "Enter the weight in whole grams, such as 1500."
    return _read(_weight, typed, message) if typed.strip() else None


def read_part(typed: str, unit: str, message: str) -> Part:
    """``unit`` is a hidden field, so that nobody means something else once the size changed."""
    if unit not in {known.value for known in SizeUnit}:
        raise wrong("This form is not complete.")
    value = read_whole(typed, message)
    try:
        return Part(value=value, unit=SizeUnit(unit))
    except ValidationError:
        raise wrong(message) from None


def read_whole(typed: str, message: str) -> int:
    """Any number of items, also none."""
    typed = typed.strip()
    if not (typed.isascii() and typed.isdigit() and len(typed) < 10):
        raise wrong(message)
    return int(typed)


def _number(typed: str, message: str) -> float:
    try:
        return float(typed.strip().replace(",", "."))
    except ValueError:
        raise wrong(message) from None


def _show_number(value: float) -> str:
    return f"{value:.10g}"


def _in_base_unit(typed: str, factor: float, message: str) -> float:
    # Rounded, because 1.005 kg would be 1004.9999999999999 g.
    return round(_number(typed, message) * factor, 6)


def _show_amount(value: float, unit: str) -> tuple[str, str]:
    """In the larger unit from 1000 on, as everywhere else."""
    larger = {"g": "kg", "ml": "l"}.get(unit)
    if larger and value >= 1000:
        return _show_number(value / 1000), larger
    return _show_number(value), unit


class Draft(BaseModel):
    """Taken from a form with ``Annotated[SomeDraft, Form()]``. An empty field gets the default,
    so all of them are empty. What a new form starts with is set when it is made."""


def read_seen[D: Draft](draft: type[D], seen: str, now: D) -> D:
    """What a form for editing started with, from its hidden field ``seen``.

    Only what is different from it was changed by the person. Compared with what is stored
    ``now``, the form would take back what others have changed since.
    """
    if not seen:
        return now
    try:
        return draft.model_validate_json(seen)
    except ValidationError:
        raise wrong("This form is not complete.") from None


class StockDraft(Draft):
    """Where new items go, and what is known about them."""

    location_id: str = ""
    expires_on: str = ""
    weight: str = ""
    count: str = ""
    left: str = ""
    """In one item, if it is already opened. Empty is a full one."""
    unit: str = ""
    """Of ``left``"""

    def add(self, event_id: UUID, product_id: UUID) -> AddRequest:
        return AddRequest(
            type="add",
            id=event_id,
            product_id=product_id,
            location_id=read_location(self.location_id),
            expires_on=read_date(self.expires_on),
            weight=read_weight(self.weight),
            left=self._left(),
            count=read_count(self.count),
        )

    def _left(self) -> Part | None:
        if not self.left.strip():
            return None
        return read_part(self.left, self.unit, "Enter what is left in it, as a whole number.")


class ParentDraft(Draft):
    """The settings of a parent product."""

    parent_name: str = ""
    default_location_id: str = ""
    minimum: str = ""
    """Empty is no minimum."""
    minimum_unit: str = "items"
    asks_for_expiry: bool = False
    asks_for_weight: bool = False
    asks_for_amount: bool = False

    @classmethod
    def of(cls, parent: ParentSummary) -> Self:
        minimum, unit = "", "items"
        if parent.minimum:
            minimum, unit = _show_amount(parent.minimum.value, parent.minimum.unit.value)
        return cls(
            parent_name=parent.name,
            default_location_id=str(parent.default_location_id),
            minimum=minimum,
            minimum_unit=unit,
            asks_for_expiry=parent.asks_for_expiry,
            asks_for_weight=parent.asks_for_weight,
            asks_for_amount=parent.asks_for_amount,
        )

    def update(self) -> ParentUpdate:
        return ParentUpdate(**self._values())

    def changed(self, seen: ParentDraft, parent: ParentSummary) -> ParentUpdate:
        """The parent product as it is now, with what is different from ``seen``."""
        now = ParentDraft.of(parent)
        pair = {"minimum", "minimum_unit"}
        fields = set(ParentDraft.model_fields)
        kept = {name for name in fields - pair if getattr(self, name) == getattr(seen, name)}
        same_minimum = self.model_dump(include=pair) == seen.model_dump(include=pair)
        kept |= pair if same_minimum else set()
        merged = self.model_dump(include=fields) | now.model_dump(include=kept)
        update = ParentDraft(**merged).update()
        return update.model_copy(update={"minimum": parent.minimum}) if same_minimum else update

    def create(self, parent_id: UUID) -> ParentCreate:
        return ParentCreate(id=parent_id, **self._values())

    def _values(self) -> dict[str, Any]:
        try:
            location_id = _uuid.validate_python(self.default_location_id)
        except ValidationError:
            raise wrong("Choose where it is usually kept.") from None
        return {
            "name": clean_name(self.parent_name),
            "default_location_id": location_id,
            "minimum": self._minimum(),
            "asks_for_expiry": self.asks_for_expiry,
            "asks_for_weight": self.asks_for_weight,
            "asks_for_amount": self.asks_for_amount,
        }

    def _minimum(self) -> Minimum | None:
        if not self.minimum.strip():
            return None
        message = "The minimum has to be a number, and a whole one for items and pieces."
        factor, unit = UNITS.get(self.minimum_unit, (1, None))
        value = _in_base_unit(self.minimum, factor, message)
        try:
            return Minimum(value=value, unit=MinimumUnit(unit.value if unit else "items"))
        except ValidationError:
            raise wrong(message) from None


class ProductDraft(Draft):
    """A product's own details."""

    name: str = ""
    brand: str = ""
    size: str = ""
    size_unit: str = "g"
    shape: str = ""
    look: str | None = None
    """The names of a drawing and a palette, or ``AUTOMATIC``. ``None`` if the form does not say,
    which leaves it as it is: there are no colours to choose without a shape. FastAPI also reads an
    empty field as ``None``."""

    @classmethod
    def of(cls, info: ProductInfo | None) -> Self:
        info = info or ProductInfo()
        size, unit = _show_amount(info.size.value, info.size.unit.value) if info.size else ("", "g")
        return cls(
            name=info.name or "",
            brand=info.brand or "",
            size=size,
            size_unit=unit,
            shape=info.shape.value if info.shape else "",
            look=look_value(info.look) if info.look else AUTOMATIC,
        )

    def changes(
        self,
        seen: ProductDraft,
        looked_up: ProductInfo | None = None,
        edited: Collection[ProductField] = (),
    ) -> ProductUpdate:
        """Only what is different from ``seen``, which the form was filled with. Everything else
        keeps following its source.

        A field with a local edit follows its source again if it says the same.
        """
        source = ProductDraft.of(looked_up)
        edits: dict[str, Any] = {}
        clear: list[ProductField] = []
        reset: list[ProductField] = []
        values = {
            ProductField.NAME: lambda: clean_name(self.name),
            ProductField.BRAND: lambda: clean_name(self.brand),
            ProductField.SIZE: self._size,
            ProductField.SHAPE: self._shape,
            ProductField.LOOK: self.chosen_look,
        }
        if self.look is None:
            del values[ProductField.LOOK]
        for field, value in values.items():
            typed = self._typed(field)
            if typed == seen._typed(field):
                continue
            # Without a source, the look follows the id of the product.
            follows = looked_up is not None or field == ProductField.LOOK
            if follows and typed == source._typed(field):
                if field in edited:
                    reset.append(field)
            elif typed[0]:
                edits[field.value] = value()
            else:
                clear.append(field)
        return ProductUpdate(edits=ProductInfo(**edits), clear=clear, reset=reset)

    def _typed(self, field: ProductField) -> tuple[str, str]:
        """To compare. 1000 g is the same as 1 kg."""
        if field == ProductField.LOOK:
            look = self.chosen_look()
            return look_value(look) if look else "", ""
        typed = getattr(self, field.value).strip()
        if field != ProductField.SIZE or not typed:
            return typed, ""
        try:
            size = self._size()
        except TinkeeperError:
            return typed, self.size_unit
        return _show_number(size.value), size.unit.value

    def _size(self) -> Size:
        message = "The size has to be a number, and a whole one for pieces."
        if self.size_unit not in UNITS:
            raise wrong("Choose a unit for the size.")
        factor, unit = UNITS[self.size_unit]
        try:
            size = Size(value=_in_base_unit(self.size, factor, message), unit=unit)
            ProductInfo(size=size)  # Has the rule for pieces
        except ValidationError:
            raise wrong(message) from None
        return size

    def chosen_look(self) -> PackageLook | None:
        """None if the shape does not have it: that of another shape stays chosen in the form,
        where it cannot be seen."""
        drawing, _, palette = (self.look or "").partition("/")
        look = PackageLook(drawing=drawing, palette=palette)
        shapes = [shape for shape in PackageShape if shape.value == self.shape]
        return look if fits(look, shapes[0] if shapes else None) else None

    def _shape(self) -> PackageShape:
        try:
            return PackageShape(self.shape)
        except ValueError:
            raise wrong("Choose one of the shapes.") from None

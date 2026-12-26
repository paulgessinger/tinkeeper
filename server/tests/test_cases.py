"""Shared test cases in ``api/cases/``.

Run by Rust (``rules``), Python (``server``), and Swift (``ios``); Android is not wired up yet
while on hold.
"""

from datetime import UTC, datetime
from pathlib import Path
from uuid import UUID

import pytest
from pydantic import BaseModel, ConfigDict

from tinkeeper import presentation
from tinkeeper.barcodes import is_shop_internal, normalise, read_typed
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.models import (
    Dated,
    Event,
    EventType,
    Measured,
    Minimum,
    MinimumUnit,
    Moved,
    Package,
    PackageLook,
    PackageShape,
    ParentRef,
    Part,
    Size,
    SizeUnit,
    Weighed,
)
from tinkeeper.packages import fits

CASES = Path(__file__).parents[2] / "api" / "cases"
_ZERO = UUID("00000000-0000-0000-0000-000000000000")
_AT = datetime(2026, 12, 22, 12, 0, tzinfo=UTC)


class _CaseModel(BaseModel):
    model_config = ConfigDict(extra="forbid")


class _TextCase(_CaseModel):
    input: str
    expected: str | None


class _ShopInternalCase(_CaseModel):
    code: str
    expected: bool


class _BarcodesCases(_CaseModel):
    normalise: list[_TextCase]
    typed: list[_TextCase]
    shop_internal: list[_ShopInternalCase]


class _PickCase(_CaseModel):
    product_id: UUID
    shape: PackageShape
    look: PackageLook | None
    drawing: str
    palette: str


class _FitsCase(_CaseModel):
    shape: PackageShape | None
    look: PackageLook
    expected: bool


class _DrawingsCases(_CaseModel):
    pick: list[_PickCase]
    fits: list[_FitsCase]


class _SizeCase(_CaseModel):
    value: float
    unit: SizeUnit
    expected: str


class _MinimumCase(_CaseModel):
    value: float
    unit: MinimumUnit
    expected: str


class _SizesCases(_CaseModel):
    format: list[_SizeCase]
    minimum: list[_MinimumCase]


class _EventInput(_CaseModel):
    type: EventType
    product_name: str
    delta: int
    moved: Moved | None = None
    dated: Dated | None = None
    weighed: Weighed | None = None
    measured: Measured | None = None
    weight: int | None = None
    amount: Part | None = None
    left: Part | None = None


class _SentenceCase(_CaseModel):
    event: _EventInput
    expected: str


class _ChangesCases(_CaseModel):
    sentences: list[_SentenceCase]


_BARCODES = _BarcodesCases.model_validate_json((CASES / "barcodes.json").read_text("utf-8"))
_DRAWINGS = _DrawingsCases.model_validate_json((CASES / "drawings.json").read_text("utf-8"))
_SIZES = _SizesCases.model_validate_json((CASES / "sizes.json").read_text("utf-8"))
_CHANGES = _ChangesCases.model_validate_json((CASES / "changes.json").read_text("utf-8"))


def test_cases_are_non_empty() -> None:
    assert _BARCODES.normalise
    assert _BARCODES.typed
    assert _BARCODES.shop_internal
    assert _DRAWINGS.pick
    assert _DRAWINGS.fits
    assert _SIZES.format
    assert _SIZES.minimum
    assert _CHANGES.sentences


@pytest.mark.parametrize(
    "case", _BARCODES.normalise, ids=[repr(case.input) for case in _BARCODES.normalise]
)
def test_barcodes_normalise(case: _TextCase) -> None:
    if case.expected is None:
        with pytest.raises(TinkeeperError) as error:
            normalise(case.input)
        assert error.value.code == ErrorCode.INVALID_BARCODE, case.input
    else:
        assert normalise(case.input) == case.expected, case.input


@pytest.mark.parametrize(
    "case", _BARCODES.typed, ids=[repr(case.input) for case in _BARCODES.typed]
)
def test_barcodes_typed(case: _TextCase) -> None:
    if case.expected is None:
        with pytest.raises(TinkeeperError) as error:
            read_typed(case.input)
        assert error.value.code == ErrorCode.INVALID_BARCODE, case.input
    else:
        assert read_typed(case.input) == case.expected, case.input


@pytest.mark.parametrize(
    "case", _BARCODES.shop_internal, ids=[repr(case.code) for case in _BARCODES.shop_internal]
)
def test_barcodes_shop_internal(case: _ShopInternalCase) -> None:
    assert is_shop_internal(case.code) is case.expected, case.code


@pytest.mark.parametrize(
    "case",
    _DRAWINGS.pick,
    ids=[
        f"{case.product_id}-{case.shape.value}-"
        f"{f'{case.look.drawing}/{case.look.palette}' if case.look else 'auto'}"
        for case in _DRAWINGS.pick
    ],
)
def test_drawings_pick(case: _PickCase) -> None:
    drawing = presentation.draw(
        Package(product_id=case.product_id, shape=case.shape, look=case.look, count=1)
    )
    assert (drawing.symbol, drawing.colour) == (case.drawing, case.palette)


@pytest.mark.parametrize(
    "case",
    _DRAWINGS.fits,
    ids=[
        f"{case.shape.value if case.shape else 'none'}-{case.look.drawing}/{case.look.palette}"
        for case in _DRAWINGS.fits
    ],
)
def test_drawings_fits(case: _FitsCase) -> None:
    assert fits(case.look, case.shape) is case.expected


@pytest.mark.parametrize(
    "case",
    _SIZES.format,
    ids=[f"{case.value}-{case.unit.value}" for case in _SIZES.format],
)
def test_sizes_format(case: _SizeCase) -> None:
    assert presentation.size(Size(value=case.value, unit=case.unit)) == case.expected


@pytest.mark.parametrize(
    "case",
    _SIZES.minimum,
    ids=[f"{case.value}-{case.unit.value}" for case in _SIZES.minimum],
)
def test_sizes_minimum(case: _MinimumCase) -> None:
    assert presentation.minimum(Minimum(value=case.value, unit=case.unit)) == case.expected


@pytest.mark.parametrize(
    "case",
    _CHANGES.sentences,
    ids=[case.expected for case in _CHANGES.sentences],
)
def test_changes_sentences(case: _SentenceCase) -> None:
    event = Event(
        id=_ZERO,
        type=case.event.type,
        product_id=_ZERO,
        product_name=case.event.product_name,
        parent=ParentRef(id=_ZERO, name=case.event.product_name),
        parent_deleted=False,
        delta=case.event.delta,
        moved=case.event.moved,
        dated=case.event.dated,
        weighed=case.event.weighed,
        measured=case.event.measured,
        weight=case.event.weight,
        amount=case.event.amount,
        left=case.event.left,
        user_name="Demo",
        created_at=_AT,
        undoes=None,
        undone_by=None,
    )
    before, after = presentation.describe(event)
    sentence = " ".join(part for part in (before, event.product_name, after) if part)
    assert sentence == case.expected

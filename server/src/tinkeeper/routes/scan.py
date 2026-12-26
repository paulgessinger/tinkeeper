"""Scanning with the camera of a browser. The camera part is in static/scan.js.

The script sends each scan as a form and puts the answer into its list, so that all texts and rules
are here. Without the script, the same forms load the whole page, and a barcode has to be typed.

A scan has an id from the browser. Its event or inbox item gets the same one, and the ids of what
follows from it are derived from it. So a scan can be sent again if the answer did not arrive.
"""

from collections.abc import Callable, Sequence
from dataclasses import dataclass, replace
from datetime import date
from enum import StrEnum
from typing import Annotated, Literal
from uuid import UUID, uuid5

from fastapi import APIRouter, Form, Request, Response
from sqlalchemy import Connection

from tinkeeper import admin, presentation, products, stock
from tinkeeper.auth import SignedIn, WebSession
from tinkeeper.barcodes import read_typed
from tinkeeper.config import Settings
from tinkeeper.db import all_or_nothing
from tinkeeper.deps import AppSettings, Db
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.models import (
    AddRequest,
    BarcodeLookup,
    Event,
    InboxCreate,
    InboxItem,
    LookupStatus,
    Lot,
    Package,
    PackageShape,
    ParentSummary,
    Part,
    Product,
    ProductInfo,
    SizeUnit,
    TakeRequest,
    UndoRequest,
)
from tinkeeper.routes.changes import explain
from tinkeeper.routes.forms import Draft, read_date, read_part, wrong
from tinkeeper.routes.pages import FROM_THIS_SITE, STATIC, page

router = APIRouter(include_in_schema=False)

DATE_READER = ["reader.wasm", "find.model", "read.model", "LICENSES.txt"]
"""The files in ``static/dates``, which are only there after ``just reader``."""

WRONG_DIGITS = "This is not a complete barcode. Check the digits."


class Mode(StrEnum):
    ASK = "ask"
    PUT_IN = "put_in"
    TAKE_OUT = "take_out"


class ScanForm(Draft):
    id: UUID
    code: str = ""
    mode: Mode = Mode.ASK
    lot_id: UUID | None = None
    """Which item is taken out, as the answer to that question."""
    count: Annotated[int, Form(ge=1, le=10_000)] | None = None
    """Only with ``lot_id``: how many are still to be taken out."""
    whole: bool = False
    """All of the item, as the answer to how much."""
    amount: str = ""
    """The other answer, in ``unit``."""
    unit: str = ""
    only_rows: bool = False
    """Sent by the script, which has the rest of the page."""


@dataclass(frozen=True, kw_only=True)
class Row:
    """What became of a scan, or what has to be answered first."""

    id: UUID
    """Of the scan, and of what is stored for it."""
    state: Literal[
        "asking",
        "choosing",
        "measuring",
        "not_in_stock",
        "shop_only",
        "stored",
        "waiting",
        "gone",
        "problem",
    ]
    name: str
    code: str = ""
    drawing: presentation.Drawing | None = None
    is_new: bool = False
    product: Product | None = None
    parent: ParentSummary | None = None
    event: Event | None = None
    lots: tuple[Lot, ...] = ()
    """To choose from. Only one if the question is how much of it."""
    held: Part | None = None
    """What is in that one."""
    amount: str = ""
    count: int = 1
    expires_on: date | None = None
    problem: str | None = None

    @property
    def can_be_dated(self) -> bool:
        """Only what was put in, or waits to be sorted out."""
        if self.event is None or self.product is None:
            return self.state == "waiting"
        return self.event.type == "add" and not self.event.undone_by

    @property
    def shows_date(self) -> bool:
        asks = self.parent is not None and self.parent.asks_for_expiry
        return self.can_be_dated and (asks or self.expires_on is not None)


@router.get("/scan")
def scan_page(request: Request, db: Db, session: WebSession, mode: Mode = Mode.ASK) -> Response:
    return _scan_page(request, db, session, [], mode)


@router.post("/scan", dependencies=FROM_THIS_SITE)
def scan(
    request: Request,
    db: Db,
    settings: AppSettings,
    session: WebSession,
    form: Annotated[ScanForm, Form()],
) -> Response:
    def rows() -> list[Row]:
        try:
            code = read_typed(form.code)
        except TinkeeperError as error:
            raise TinkeeperError(error.code, WRONG_DIGITS) from None
        return _scan(db, settings, session, form.model_copy(update={"code": code}))

    return _answer(request, db, session, form, rows)


class RowForm(Draft):
    expires_on: str = ""
    only_rows: bool = False


@router.post("/scan/{scan_id}/undo", dependencies=FROM_THIS_SITE)
def undo(
    request: Request, db: Db, session: WebSession, scan_id: UUID, form: Annotated[RowForm, Form()]
) -> Response:
    """Also takes something unknown out of the inbox."""
    household_id = session.household_id
    row = _stored(db, household_id, scan_id)

    def rows() -> list[Row]:
        if row.state == "stored" and row.event and not row.event.undone_by:
            back = UndoRequest(type="undo", id=uuid5(scan_id, "undo"), event_id=scan_id)
            stock.record_event(db, household_id, session.user, back)
        elif row.state == "waiting":
            stock.discard_inbox_item(db, household_id, scan_id)
        return [_stored(db, household_id, scan_id)]

    return _answer(request, db, session, form, rows, scan_id)


@router.post("/scan/{scan_id}/expiry", dependencies=FROM_THIS_SITE)
def set_expiry(
    request: Request, db: Db, session: WebSession, scan_id: UUID, form: Annotated[RowForm, Form()]
) -> Response:
    """As in the app: what was put in is undone and put in again with the date."""
    household_id = session.household_id
    _stored(db, household_id, scan_id)

    def rows() -> list[Row]:
        expires_on = read_date(form.expires_on)
        if expires_on is None:
            raise wrong("Enter the expiry date.")
        again_id = uuid5(scan_id, f"by {expires_on}")
        with all_or_nothing(db):
            row = _stored(db, household_id, scan_id)
            if row.can_be_dated and row.expires_on == expires_on:
                return [row]
            if _find(db, household_id, again_id) is None:
                _date(db, session, row, again_id, expires_on)
        return [_stored(db, household_id, again_id)]

    return _answer(request, db, session, form, rows, scan_id)


def _date(db: Connection, session: SignedIn, row: Row, again_id: UUID, expires_on: date) -> None:
    household_id = session.household_id
    if row.event is None:
        if not row.can_be_dated:
            message = "This scan is not waiting any more."
            raise TinkeeperError(ErrorCode.ALREADY_RESOLVED, message)
        item = stock.get_inbox_item(db, household_id, row.id)
        stock.discard_inbox_item(db, household_id, item.id)
        dated = InboxCreate(
            id=again_id,
            code=item.code,
            scans=item.scans,
            location_id=item.location_id,
            expires_on=expires_on,
        )
        stock.add_to_inbox(db, household_id, session.user, dated)
        return
    if not (row.event.type == "add" and row.product and row.parent):
        raise wrong("Only what was put in can get a date.")
    back = UndoRequest(type="undo", id=uuid5(row.id, "undo"), event_id=row.id)
    if stock.record_event(db, household_id, session.user, back).replayed:
        raise TinkeeperError(ErrorCode.ALREADY_UNDONE, "This was undone before.")
    again = AddRequest(
        type="add",
        id=again_id,
        product_id=row.product.id,
        location_id=row.parent.default_location_id,
        expires_on=expires_on,
        weight=row.event.weight,
        count=row.event.delta,
    )
    stock.record_event(db, household_id, session.user, again)


# What becomes of a scan


def _scan(db: Connection, settings: Settings, session: SignedIn, form: ScanForm) -> list[Row]:
    household_id = session.household_id
    row = None if form.mode == Mode.ASK else _find(db, household_id, form.id)
    if row:
        _check_same(db, household_id, row, form)
        if form.mode == Mode.PUT_IN:
            return [row]
    lookup = products.look_up(db, household_id, settings, form.code)
    if row is None:
        if lookup.status == LookupStatus.SHOP_INTERNAL:
            return [Row(id=form.id, state="shop_only", name=lookup.code, code=lookup.code)]
        match form.mode:
            case Mode.ASK:
                return [_of(form, lookup, "asking")]
            case Mode.PUT_IN:
                row = _put_in(db, session, form, lookup)
            case Mode.TAKE_OUT:
                row = _take_out(db, session, form, lookup)
    if not row.event or row.event.type == "add" or row.event.amount:
        return [row]
    # The item it was taken from had fewer than the barcode stands for.
    left = (form.count or lookup.items_per_scan) + row.event.delta
    if left <= 0:
        return [row]
    rest = ScanForm(id=uuid5(form.id, "rest"), code=form.code, mode=form.mode, count=left)
    return [*_scan(db, settings, session, rest), row]


def _put_in(db: Connection, session: SignedIn, form: ScanForm, lookup: BarcodeLookup) -> Row:
    household_id, product = session.household_id, lookup.product
    if product is None:
        item = InboxCreate(id=form.id, code=lookup.code, scans=1)
        stock.add_to_inbox(db, household_id, session.user, item)
        return _stored(db, household_id, form.id)
    parent = stock.get_parent(db, household_id, product.parent.id).parent
    event = AddRequest(
        type="add",
        id=form.id,
        product_id=product.id,
        location_id=parent.default_location_id,
        expires_on=None,
        count=lookup.items_per_scan,
    )
    stock.record_event(db, household_id, session.user, event)
    return _stored(db, household_id, form.id)


def _take_out(db: Connection, session: SignedIn, form: ScanForm, lookup: BarcodeLookup) -> Row:
    household_id, product = session.household_id, lookup.product
    lots = product.lots if product else []
    wanted = form.count or lookup.items_per_scan
    lot, problem = None, None
    if form.lot_id:
        lot = next((lot for lot in lots if lot.id == form.lot_id), None)
        if lot is None:
            _, other = stock.get_lot(db, household_id, form.lot_id)
            if product is None or other.id != product.id:
                raise TinkeeperError(ErrorCode.NOT_FOUND, "This item does not exist")
            problem = "There is nothing left of that one."
    elif len(lots) == 1:
        lot = lots[0]
    if lot is None:
        row = _of(form, lookup, "choosing" if lots else "not_in_stock")
        return replace(row, count=wanted, problem=problem)
    count = min(wanted, lot.count)
    event = TakeRequest(type="use", id=form.id, lot_id=lot.id, count=count)
    if product and not form.whole:
        parent = stock.get_parent(db, household_id, product.parent.id).parent
        # Also not for what is still missing of a multipack.
        is_one = lookup.items_per_scan == 1 and wanted == 1
        if form.amount or (is_one and presentation.asks_how_much(lot, product, parent)):
            held = presentation.held(lot, product.info.size)
            if held is None:
                raise wrong("Nobody knows any more how much is in it. Scan it again.")
            one = "1" if held.unit == SizeUnit.PIECES else ""
            asking = replace(_of(form, lookup, "measuring"), lots=(lot,), held=held, amount=one)
            if not form.amount:
                return asking
            try:
                message = "Enter how much, as a whole number."
                amount = read_part(form.amount, form.unit, message)
            except TinkeeperError as error:
                return replace(asking, amount=form.amount, problem=explain(error))
            if amount.unit != held.unit:
                return replace(asking, problem="Its size was changed. Enter how much again.")
            if amount.value > held.value:
                problem = f"There is only {presentation.part(held)} left in it."
                return replace(asking, amount=form.amount, problem=problem)
            event = event.model_copy(update={"amount": amount, "count": 1})
    try:
        stock.record_event(db, household_id, session.user, event)
    except TinkeeperError as error:
        if error.code != ErrorCode.NOT_ENOUGH_STOCK:
            raise
        problem = "Somebody else has just taken some. Please choose again."
        return replace(_of(form, lookup, "choosing"), count=wanted, problem=problem)
    return _stored(db, household_id, form.id)


def _check_same(db: Connection, household_id: UUID, row: Row, form: ScanForm) -> None:
    """Going back to a form and typing something else must not look as if that was stored."""
    if row.event:
        known = products.look_up_here(db, household_id, form.code)
        is_same = (
            known is not None
            and known.product is not None
            and known.product.id == row.event.product_id
            and row.event.type == ("add" if form.mode == Mode.PUT_IN else "use")
            and _is_same_part(row.event, form)
        )
    else:
        is_same = row.code == form.code and form.mode == Mode.PUT_IN
    if not is_same:
        raise TinkeeperError(ErrorCode.ID_REUSED, "This form was sent before")


def _is_same_part(event: Event, form: ScanForm) -> bool:
    if form.whole:
        return event.amount is None
    if not form.amount:
        return True
    try:
        return event.amount == read_part(form.amount, form.unit, "")
    except TinkeeperError:
        return False


def _of(
    form: ScanForm,
    lookup: BarcodeLookup,
    state: Literal["asking", "choosing", "measuring", "not_in_stock"],
) -> Row:
    if product := lookup.product:
        return Row(
            id=form.id,
            state=state,
            name=stock.full_name(product),
            code=lookup.code,
            drawing=presentation.draw(presentation.one(product)),
            product=product,
            lots=tuple(
                sorted(product.lots, key=lambda lot: (lot.expires_on is None, lot.expires_on))
            ),
        )
    name, drawing = _unknown(form.id, lookup.info)
    return Row(id=form.id, state=state, name=name, code=lookup.code, drawing=drawing, is_new=True)


def _unknown(scan_id: UUID, info: ProductInfo | None) -> tuple[str, presentation.Drawing]:
    shape = (info and info.shape) or PackageShape.OTHER
    drawing = presentation.draw(Package(product_id=scan_id, shape=shape, count=1))
    return (info and info.name) or "New product", drawing


def _find(db: Connection, household_id: UUID, scan_id: UUID) -> Row | None:
    """What was stored for it, as it is now."""
    if event := stock.find_change(db, household_id, scan_id):
        row = Row(id=scan_id, state="stored", name=event.product_name, event=event)
        if event.product_id not in products.all_product_ids(db, household_id):
            return row
        (product,) = products.get_products(db, household_id, [event.product_id])
        return replace(
            row,
            name=stock.full_name(product),
            drawing=presentation.draw(presentation.one(product)),
            product=product,
            parent=stock.get_parent(db, household_id, product.parent.id).parent,
            expires_on=_expiry(db, household_id, event),
        )
    try:
        item = stock.get_inbox_item(db, household_id, scan_id)
    except TinkeeperError:
        return None
    return _of_item(db, household_id, item)


def _expiry(db: Connection, household_id: UUID, event: Event) -> date | None:
    if event.type != "add":
        return None
    return next((lot.expires_on for lot in stock.changed_lots(db, household_id, event.id)), None)


def _of_item(db: Connection, household_id: UUID, item: InboxItem) -> Row:
    is_waiting = any(other.id == item.id for other in stock.list_inbox(db, household_id))
    name, drawing = _unknown(item.id, item.info)
    state = "waiting" if is_waiting else "gone"
    return Row(
        id=item.id,
        state=state,
        name=name,
        code=item.code,
        drawing=drawing,
        is_new=True,
        expires_on=item.expires_on,
    )


def _stored(db: Connection, household_id: UUID, scan_id: UUID) -> Row:
    row = _find(db, household_id, scan_id)
    if row is None:
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This scan does not exist")
    return row


# Answers


def _answer(
    request: Request,
    db: Connection,
    session: SignedIn,
    form: ScanForm | RowForm,
    do: Callable[[], list[Row]],
    scan_id: UUID | None = None,
) -> Response:
    status = 200
    try:
        rows = do()
    except TinkeeperError as error:
        status, problem = error.status, explain(error)
        if isinstance(form, ScanForm):
            row = Row(id=form.id, state="problem", name=form.code or "Barcode")
        else:
            assert scan_id
            row = _stored(db, session.household_id, scan_id)
        rows = [replace(row, problem=problem)]
    if form.only_rows:
        context = _context(db, session, rows)
        return page(request, "scan_rows.html", context, status, session)
    mode = form.mode if isinstance(form, ScanForm) else Mode.ASK
    return _scan_page(request, db, session, rows, mode, status)


def _scan_page(
    request: Request,
    db: Connection,
    session: SignedIn,
    rows: Sequence[Row],
    mode: Mode,
    status: int = 200,
) -> Response:
    reads_dates = all((STATIC / "dates" / name).exists() for name in DATE_READER)
    context = _context(db, session, rows) | {"mode": mode, "reads_dates": reads_dates}
    return page(request, "scan.html", context, status, session, scans=True)


def _context(db: Connection, session: SignedIn, rows: Sequence[Row]) -> dict[str, object]:
    places = admin.list_locations(db, session.household_id)
    return {"rows": rows, "names": {place.id: place.name for place in places}}

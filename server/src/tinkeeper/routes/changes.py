"""Changing the stock on the web: putting in, taking out, moving, correcting and undoing."""

from typing import Annotated, Literal
from uuid import UUID

from fastapi import APIRouter, Form, Query, Request, Response
from sqlalchemy import Connection

from tinkeeper import admin, presentation, products, stock
from tinkeeper.auth import SignedIn, WebSession
from tinkeeper.deps import Db
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.models import (
    CorrectRequest,
    EventRequest,
    Lot,
    MoveRequest,
    Product,
    SetExpiryRequest,
    SetLeftRequest,
    SetWeightRequest,
    SizeUnit,
    TakeRequest,
    UndoRequest,
)
from tinkeeper.routes.forms import (
    Draft,
    StockDraft,
    read_count,
    read_date,
    read_location,
    read_part,
    read_weight,
    read_whole,
    wrong,
)
from tinkeeper.routes.pages import FROM_THIS_SITE, go_changed, page
from tinkeeper.routes.web import show_history, show_parent

router = APIRouter(include_in_schema=False)


def explain(error: TinkeeperError) -> str:
    """What to say in a form that can be sent again. What does not exist has no form."""
    if error.code == ErrorCode.NOT_FOUND:
        raise error
    if error.code == ErrorCode.ID_REUSED:
        # The browser went back to a form that was sent before.
        return "This form was sent before. Check what is at home, and send it again if needed."
    return error.message


# Putting in


class AddDraft(StockDraft):
    # FastAPI only reads a form into one model, so the id has to be in it.
    id: UUID


@router.get("/products/{product_id}/add")
def add_page(
    request: Request,
    db: Db,
    session: WebSession,
    product_id: UUID,
    count: Annotated[int, Query(ge=1, le=10_000)] = 1,
) -> Response:
    """``count`` is what a scanned barcode stands for."""
    (product,) = products.get_products(db, session.household_id, [product_id])
    parent = stock.get_parent(db, session.household_id, product.parent.id).parent
    draft = StockDraft(location_id=str(parent.default_location_id), count=str(count))
    return _add_page(request, db, session, product, draft)


@router.post("/products/{product_id}/add", dependencies=FROM_THIS_SITE)
def add(
    request: Request,
    db: Db,
    session: WebSession,
    product_id: UUID,
    draft: Annotated[AddDraft, Form()],
) -> Response:
    (product,) = products.get_products(db, session.household_id, [product_id])
    try:
        event = draft.add(draft.id, product_id)
        stock.record_event(db, session.household_id, session.user, event)
    except TinkeeperError as error:
        return _add_page(request, db, session, product, draft, error)
    return go_changed(f"/parents/{product.parent.id}", draft.id)


def _add_page(
    request: Request,
    db: Connection,
    session: SignedIn,
    product: Product,
    draft: StockDraft,
    error: TinkeeperError | None = None,
) -> Response:
    parent = stock.get_parent(db, session.household_id, product.parent.id).parent
    full = presentation.full_size(product.info.size)
    # What gets weighed holds as much as it weighs, which nobody has typed yet.
    is_weighed = full is None and (parent.asks_for_weight or bool(draft.weight))
    context: dict[str, object] = {
        "product": product,
        "name": stock.full_name(product),
        "asks_for_expiry": parent.asks_for_expiry,
        "asks_for_weight": parent.asks_for_weight and product.info.size is None,
        "full": full,
        "left_unit": full.unit if full else SizeUnit.GRAM if is_weighed else None,
        "locations": admin.list_locations(db, session.household_id),
        "draft": draft,
        "problem": explain(error) if error else None,
    }
    return page(request, "add.html", context, error.status if error else 200, session)


# Items at home


class LotDraft(Draft):
    type: Literal["use", "discard", "move", "set_expiry", "set_weight", "set_left", "correct"]
    id: UUID
    count: str = ""
    seen: str = ""
    """How many the page showed. Corrections are relative, so that changes made since count."""
    location_id: str = ""
    expires_on: str = ""
    weight: str = ""
    part: bool = False
    """Only as much of one item as ``amount`` says is taken out."""
    amount: str = ""
    left: str = ""
    full: bool = False
    """Nothing is missing, instead of ``left``."""
    unit: str = ""
    """Of ``amount`` and ``left``"""

    def event(self, lot_id: UUID) -> EventRequest:
        if self.type == "correct":
            return CorrectRequest(type="correct", id=self.id, lot_id=lot_id, delta=self._delta())
        if self.type in ("use", "discard") and self.part:
            amount = read_part(self.amount, self.unit, "Enter how much, as a whole number.")
            return TakeRequest(type=self.type, id=self.id, lot_id=lot_id, count=1, amount=amount)
        count = read_count(self.count)
        match self.type:
            case "use" | "discard":
                return TakeRequest(type=self.type, id=self.id, lot_id=lot_id, count=count)
            case "move":
                location_id = read_location(self.location_id)
                return MoveRequest(
                    type="move", id=self.id, lot_id=lot_id, location_id=location_id, count=count
                )
            case "set_expiry":
                expires_on = read_date(self.expires_on)
                return SetExpiryRequest(
                    type="set_expiry", id=self.id, lot_id=lot_id, expires_on=expires_on, count=count
                )
            case "set_weight":
                weight = read_weight(self.weight)
                return SetWeightRequest(
                    type="set_weight", id=self.id, lot_id=lot_id, weight=weight, count=count
                )

            case "set_left":
                message = "Enter what is left, as a whole number. If nothing is, take it out."
                left = None if self.full else read_part(self.left, self.unit, message)
                return SetLeftRequest(
                    type="set_left", id=self.id, lot_id=lot_id, left=left, count=count
                )

    def _delta(self) -> int:
        counted = read_whole(self.count, "Enter how many there are, as a whole number.")
        delta = counted - read_whole(self.seen, "This form is not complete.")
        if abs(delta) > 10_000:
            raise wrong("Correct the count by up to 10000 at a time.")
        return delta


@router.get("/lots/{lot_id}")
def lot_page(request: Request, db: Db, session: WebSession, lot_id: UUID) -> Response:
    lot, product = stock.get_lot(db, session.household_id, lot_id)
    if lot.count == 0:
        return _nothing_left(request, db, session, product)
    return _lot_page(request, db, session, lot, product)


@router.post("/lots/{lot_id}", dependencies=FROM_THIS_SITE)
def change_lot(
    request: Request,
    db: Db,
    session: WebSession,
    lot_id: UUID,
    draft: Annotated[LotDraft, Form()],
) -> Response:
    try:
        result = stock.record_event(db, session.household_id, session.user, draft.event(lot_id))
    except TinkeeperError as error:
        if error.code == ErrorCode.NOT_FOUND:
            raise
        lot, product = stock.get_lot(db, session.household_id, lot_id)
        if lot.count == 0:
            return _nothing_left(request, db, session, product)
        return _lot_page(request, db, session, lot, product, draft, error)
    return go_changed(f"/parents/{result.event.parent.id}", draft.id)


def _nothing_left(
    request: Request, db: Connection, session: SignedIn, product: Product
) -> Response:
    """For example if someone else was faster."""
    problem = TinkeeperError(ErrorCode.NOT_ENOUGH_STOCK, "There is nothing left of this item.")
    return show_parent(request, db, session, product.parent.id, problem)


def _lot_page(
    request: Request,
    db: Connection,
    session: SignedIn,
    lot: Lot,
    product: Product,
    draft: LotDraft | None = None,
    error: TinkeeperError | None = None,
) -> Response:
    parent = stock.get_parent(db, session.household_id, product.parent.id).parent
    locations = admin.list_locations(db, session.household_id)
    context: dict[str, object] = {
        "lot": lot,
        "product": product,
        "name": stock.full_name(product),
        "drawing": presentation.draw(presentation.one(product)),
        "place": next(place.name for place in locations if place.id == lot.location_id),
        "others": [place for place in locations if place.id != lot.location_id],
        "can_weigh": lot.weight is not None
        or (parent.asks_for_weight and product.info.size is None),
        "held": presentation.held(lot, product.info.size),
        "full": presentation.full(lot, product.info.size),
        "asks_how_much": presentation.asks_how_much(lot, product, parent),
        "draft": draft,
        "problem": explain(error) if error else None,
    }
    return page(request, "lot.html", context, error.status if error else 200, session)


# Undoing


@router.post("/events/{event_id}/undo", dependencies=FROM_THIS_SITE)
def undo(
    request: Request,
    db: Db,
    session: WebSession,
    event_id: UUID,
    id: Annotated[UUID, Form()],
    from_history: Annotated[bool, Form()] = False,
) -> Response:
    event = UndoRequest(type="undo", id=id, event_id=event_id)
    try:
        result = stock.record_event(db, session.household_id, session.user, event)
    except TinkeeperError as error:
        found = stock.find_change(db, session.household_id, event_id)
        if error.code == ErrorCode.NOT_FOUND or found is None:
            raise
        if from_history or found.parent_deleted:
            return show_history(request, db, session, problem=error)
        return show_parent(request, db, session, found.parent.id, error)
    if from_history:
        return go_changed("/history", id)
    return go_changed(f"/parents/{result.event.parent.id}", id)

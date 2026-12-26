"""Stock: locations, parent products, events, history and the inbox.

What a change does is decided by the rules, see ``rules.py``. This turns requests into commands,
and what the rules return into the models of the API.
"""

from typing import Any, NoReturn
from uuid import UUID

from pydantic import TypeAdapter
from sqlalchemy import ColumnElement, Connection, select, tuple_

from tinkeeper import rules
from tinkeeper.clock import today
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.models import (
    AddRequest,
    CorrectRequest,
    Event,
    EventRequest,
    EventResult,
    History,
    InboxCreate,
    InboxItem,
    InboxResolve,
    Location,
    LocationCreate,
    Lot,
    MoveRequest,
    ParentCreate,
    ParentDetail,
    ParentMerge,
    ParentSummary,
    ParentUpdate,
    Product,
    ProductList,
    SetExpiryRequest,
    SetLeftRequest,
    SetWeightRequest,
    Stock,
    TakeRequest,
    UndoRequest,
    User,
)
from tinkeeper.products import get_products
from tinkeeper.rules import change, household, with_events
from tinkeeper.schema import event_changes, events, in_household, one, products

_SUMMARIES = TypeAdapter(list[ParentSummary])
_INBOX = TypeAdapter(list[InboxItem])


# Locations and parent products


def get_stock(db: Connection, household_id: UUID) -> Stock:
    return Stock.model_validate_json(household(db, household_id).stock(today().isoformat()))


def create_location(db: Connection, household_id: UUID, request: LocationCreate) -> Location:
    """Sent again, it returns the location as it is now."""
    new = {"type": "create_location", "location_id": request.id, "name": request.name}
    changed, _ = change(db, household_id, new)
    location = changed.location(str(request.id))
    if location is None:
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This location does not exist")
    return Location.model_validate_json(location)


def search_parents(db: Connection, household_id: UUID, query: str) -> list[ParentSummary]:
    """By their name, or the name or brand of their products, also without stock.

    An empty query returns all of them.
    """
    return _SUMMARIES.validate_json(household(db, household_id).search_parents(query))


def list_products(db: Connection, household_id: UUID) -> ProductList:
    """Also what Home hides."""
    return ProductList.model_validate_json(household(db, household_id).list_products())


def create_parent(db: Connection, household_id: UUID, request: ParentCreate) -> ParentSummary:
    """Sent again, it returns the parent product as it is now. If it was deleted, it is not
    found."""
    new = {"type": "create_parent", "parent_id": request.id, **_settings(request)}
    changed, _ = change(db, household_id, new)
    return rules.parent_detail(changed, request.id).parent


def get_parent(db: Connection, household_id: UUID, parent_id: UUID) -> ParentDetail:
    detail = rules.parent_detail(household(db, household_id), parent_id)
    in_parent = in_household(products, household_id) & (products.c.parent_id == parent_id)
    of_children = events.c.product_id.in_(select(products.c.id).where(in_parent))
    last = find_events(db, household_id, of_children, limit=1)
    return detail.model_copy(update={"last_event": last[0] if last else None})


def update_parent(
    db: Connection, household_id: UUID, parent_id: UUID, request: ParentUpdate
) -> ParentSummary:
    edit = {
        "type": "edit_parent",
        "parent_id": parent_id,
        "no_minimum": request.minimum is None,
        **_settings(request),
    }
    changed, _ = change(db, household_id, edit)
    return rules.parent_detail(changed, parent_id).parent


def delete_parent(
    db: Connection, household_id: UUID, parent_id: UUID, product_count: int | None = None
) -> None:
    """With its products, or not at all. Sent again, nothing changes.

    ``product_count`` is how many products somebody was told about. With another number it is
    refused, so that nothing is deleted that they do not know of.
    """
    delete = {"type": "delete_parent", "parent_id": parent_id, "product_count": product_count}
    change(db, household_id, delete)


def merge_parent(
    db: Connection, household_id: UUID, parent_id: UUID, request: ParentMerge
) -> ParentSummary:
    """Sent again, the parent product is gone already and nothing changes."""
    merge = {"type": "merge_parent", "parent_id": parent_id, "into_id": request.into_id}
    changed, _ = change(db, household_id, merge)
    # That one can have been merged into another one before.
    into_id = UUID(changed.current_parent(str(request.into_id)))
    return rules.parent_detail(changed, into_id).parent


def _settings(request: ParentCreate | ParentUpdate) -> dict[str, Any]:
    # Older apps do not send all that it asks for, and must not reset it.
    asks = {"asks_for_expiry", "asks_for_weight", "asks_for_amount"}
    fields = {"name", "default_location_id", "minimum"} | asks
    return request.model_dump(mode="json", include=fields, exclude_none=True)


# Events


def record_event(
    db: Connection, household_id: UUID, user: User, request: EventRequest
) -> EventResult:
    content = request.model_dump(mode="json", exclude={"id", "lot_id"})
    if not isinstance(request, AddRequest | UndoRequest):
        content["lot"] = _lot_ref(db, household_id, request)
    return _record(db, household_id, user, request.id, content)


def _lot_ref(
    db: Connection,
    household_id: UUID,
    request: TakeRequest
    | MoveRequest
    | SetExpiryRequest
    | SetWeightRequest
    | SetLeftRequest
    | CorrectRequest,
) -> dict[str, Any]:
    """What makes the lot unique, which never changes. Commands do not name lots by their id."""
    lot = _stored_lot(db, household_id, request.lot_id)
    return lot.model_dump(mode="json", exclude={"id", "count"})


def _record(
    db: Connection, household_id: UUID, user: User, event_id: UUID, content: dict[str, Any]
) -> EventResult:
    changed, replayed = change(db, household_id, content, user_id=user.id, command_id=event_id)
    result = changed.event_result(str(event_id), replayed)
    if result is None:
        # A phone sent the same before, too late to change anything, see `rules.answer`.
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This change does not exist")
    return EventResult.model_validate_json(result)


def _stored_lot(db: Connection, household_id: UUID, lot_id: UUID) -> Lot:
    lot = household(db, household_id).lot(str(lot_id))
    if lot is None:
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This item does not exist")
    return Lot.model_validate_json(lot)


def get_lot(db: Connection, household_id: UUID, lot_id: UUID) -> tuple[Lot, Product]:
    """Also if it is empty by now."""
    lot = _stored_lot(db, household_id, lot_id)
    return lot, get_products(db, household_id, [lot.product_id])[0]


def find_events(
    db: Connection, household_id: UUID, condition: ColumnElement[bool] | None, limit: int
) -> list[Event]:
    """Newest first. Also those of deleted products, which nothing else shows.

    Without those that changed nothing, because somebody else had taken it all before.
    """
    changes = select(event_changes.c.event_id).where(
        event_changes.c.household_id == events.c.household_id,
        event_changes.c.event_id == events.c.id,
    )
    query = (
        select(events.c.id)
        .where(in_household(events, household_id), changes.exists())
        .order_by(events.c.made_at.desc(), events.c.changed.desc(), events.c.id.desc())
        .limit(limit)
    )
    if condition is not None:
        query = query.where(condition)
    ids = db.scalars(query).all()
    home = with_events(db, household_id, household(db, household_id), events.c.id.in_(ids))
    found = [home.event(str(event_id)) for event_id in ids]
    return [Event.model_validate_json(event) for event in found if event is not None]


def find_change(db: Connection, household_id: UUID, event_id: UUID) -> Event | None:
    found = find_events(db, household_id, events.c.id == event_id, limit=1)
    return found[0] if found else None


def changed_lots(db: Connection, household_id: UUID, event_id: UUID) -> list[Lot]:
    """Those that an event changed, as they are now, even if empty."""
    query = select(event_changes.c.lot_id).where(
        in_household(event_changes, household_id), event_changes.c.event_id == event_id
    )
    return [_stored_lot(db, household_id, lot_id) for lot_id in db.scalars(query)]


def full_name(product: Product) -> str:
    """With the brand in front, unless the name starts with it already."""
    name, brand = product.display_name, product.info.brand
    if brand is None or name.casefold().startswith(brand.casefold()):
        return name
    return f"{brand} {name}"


def get_history(db: Connection, household_id: UUID, before: UUID | None, limit: int) -> History:
    condition = None
    if before is not None:
        place = tuple_(events.c.made_at, events.c.changed, events.c.id)
        row = db.execute(select(*place).where(one(events, household_id, before))).one_or_none()
        if row is None:
            raise TinkeeperError(ErrorCode.NOT_FOUND, "This change does not exist")
        condition = place < tuple_(*row)
    found = find_events(db, household_id, condition, limit + 1)
    page = found[:limit]
    return History(events=page, next_before=page[-1].id if len(found) > limit else None)


# Inbox


def list_inbox(db: Connection, household_id: UUID) -> list[InboxItem]:
    """Oldest first."""
    return _INBOX.validate_json(household(db, household_id).list_inbox())


def get_inbox_item(db: Connection, household_id: UUID, item_id: UUID) -> InboxItem:
    """Also if it was sorted out or discarded by now."""
    return _inbox_item(household(db, household_id).inbox_item(str(item_id)))


def add_to_inbox(db: Connection, household_id: UUID, user: User, request: InboxCreate) -> InboxItem:
    content = {
        "type": "add_to_inbox",
        "item_id": request.id,
        **request.model_dump(mode="json", exclude={"id"}),
    }
    changed, _ = change(db, household_id, content, user_id=user.id)
    return _inbox_item(changed.inbox_item(str(request.id)))


def resolve_inbox_item(
    db: Connection, household_id: UUID, user: User, item_id: UUID, request: InboxResolve
) -> EventResult:
    content = {
        "type": "resolve_inbox",
        "item_id": item_id,
        **request.model_dump(mode="json", exclude={"event_id"}),
    }
    return _record(db, household_id, user, request.event_id, content)


def discard_inbox_item(db: Connection, household_id: UUID, item_id: UUID) -> None:
    change(db, household_id, {"type": "discard_inbox", "item_id": item_id})


def _inbox_item(item: str | None) -> InboxItem:
    if item is None:
        _no_inbox_item()
    return InboxItem.model_validate_json(item)


def _no_inbox_item() -> NoReturn:
    raise TinkeeperError(ErrorCode.NOT_FOUND, "This inbox item does not exist")

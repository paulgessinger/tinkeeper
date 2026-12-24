"""Stock: locations, parent products, events, history and the inbox."""

from collections import defaultdict
from collections.abc import Callable
from datetime import date, timedelta
from math import ceil, isfinite
from typing import Any, NoReturn
from uuid import UUID

from sqlalchemy import (
    ColumnElement,
    Connection,
    Row,
    Table,
    delete,
    func,
    insert,
    or_,
    select,
    true,
    update,
)
from sqlalchemy.exc import IntegrityError

from tinkeeper import barcodes as barcode_rules
from tinkeeper.clock import now, today
from tinkeeper.db import transaction
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.models import (
    AddRequest,
    CorrectRequest,
    Dated,
    Event,
    EventRequest,
    EventResult,
    EventType,
    ExpiringLot,
    History,
    InboxCreate,
    InboxItem,
    InboxResolve,
    Location,
    LocationCreate,
    Lot,
    Minimum,
    MinimumUnit,
    Moved,
    MoveRequest,
    Package,
    PackageShape,
    ParentCreate,
    ParentDetail,
    ParentMerge,
    ParentProducts,
    ParentRef,
    ParentSummary,
    ParentUpdate,
    Price,
    Product,
    ProductList,
    SetExpiryRequest,
    SetWeightRequest,
    Size,
    SizeUnit,
    Stock,
    TakeRequest,
    UndoRequest,
    User,
    Weighed,
)
from tinkeeper.names import fold
from tinkeeper.products import (
    all_product_ids,
    get_products,
    hold,
    mark_deleted,
    rename_product,
    require_parent,
    require_product,
    stored_info,
    to_lot,
    was_there,
)
from tinkeeper.receipts import link_key
from tinkeeper.schema import (
    WITH_DELETED,
    barcodes,
    event_changes,
    events,
    ever_in_household,
    id_of_lot,
    in_household,
    inbox,
    locations,
    lots,
    one,
    parents,
    products,
    receipt_lines,
    receipt_links,
    receipts,
    users,
)

USE_SOON = timedelta(days=14)
MOST_MISSING = 10_000
"""How many missing items to draw. Nobody can tell more apart."""

_WAITING = inbox.c.event_id.is_(None) & inbox.c.discarded_at.is_(None)


# Locations and parent products


def get_stock(db: Connection, household_id: UUID) -> Stock:
    in_stock = (
        select(products.c.parent_id)
        .join_from(products, lots)
        .where(in_household(products, household_id), lots.c.count > 0)
    )
    shelves = _shelves(
        db, household_id, or_(parents.c.minimum_unit.is_not(None), parents.c.id.in_(in_stock))
    )
    rows = db.execute(select(locations).where(in_household(locations, household_id)))
    last_day = today() + USE_SOON
    use_soon = [
        ExpiringLot(
            lot_id=lot.id,
            product_id=product.id,
            parent=product.parent,
            shape=_shape(product),
            look=product.info.look,
            expires_on=lot.expires_on,
            weight=lot.weight,
            count=lot.count,
        )
        for _, children in shelves
        for product in children
        for lot in product.lots
        if lot.expires_on is not None and lot.expires_on <= last_day
    ]
    # Sorting keeps the order of the parents for lots with the same date.
    use_soon.sort(key=lambda lot: lot.expires_on)
    return Stock(
        parents=[summary for summary, _ in shelves],
        use_soon=use_soon,
        locations=[
            Location(id=row.id, name=row.name)
            for row in sorted(rows, key=lambda row: fold(row.name))
        ],
        inbox_count=db.execute(
            select(func.count())
            .select_from(inbox)
            .where(in_household(inbox, household_id), _WAITING)
        ).scalar_one(),
    )


def create_location(db: Connection, household_id: UUID, request: LocationCreate) -> Location:
    """Sent again, it returns the location as it is now."""

    def find() -> Location | None:
        row = db.execute(
            select(locations).where(one(locations, household_id, request.id))
        ).one_or_none()
        return None if row is None else Location(id=row.id, name=row.name)

    with transaction(db):
        if location := find():
            return location
        try:
            with db.begin_nested():
                db.execute(
                    insert(locations).values(
                        household_id=household_id,
                        id=request.id,
                        name=request.name,
                        name_key=request.name.casefold(),
                    )
                )
        except IntegrityError:
            if location := find():
                return location
            _check_name(db, household_id, locations, request.name)
            raise
    return Location(id=request.id, name=request.name)


def search_parents(db: Connection, household_id: UUID, query: str) -> list[ParentSummary]:
    """By their name, or the name or brand of their products, also without stock.

    An empty query returns all of them.
    """
    # In Python, because the names of products are merged from several sources.
    wanted = fold(query.strip())
    rows = db.execute(select(parents).where(in_household(parents, household_id)))
    found = {row.id for row in rows if wanted in fold(row.name)}
    if wanted:
        for product in get_products(db, household_id, all_product_ids(db, household_id)):
            if wanted in fold(f"{product.info.brand or ''} {product.display_name}"):
                found.add(product.parent.id)
    return [summary for summary, _ in _shelves(db, household_id, parents.c.id.in_(found))]


def list_products(db: Connection, household_id: UUID) -> ProductList:
    """Also what Home hides."""
    return ProductList(
        parents=[
            ParentProducts(parent=summary, products=children)
            for summary, children in _shelves(db, household_id, true())
        ]
    )


def create_parent(db: Connection, household_id: UUID, request: ParentCreate) -> ParentSummary:
    """Sent again, it returns the parent product as it is now. If it was deleted, it is not
    found."""

    def is_stored() -> bool:
        return was_there(db, parents, household_id, request.id)

    with transaction(db):
        if not is_stored():
            _check_location(db, household_id, request.default_location_id)
            try:
                with db.begin_nested():
                    db.execute(
                        insert(parents).values(
                            household_id=household_id, id=request.id, **_parent_values(request)
                        )
                    )
            except IntegrityError:
                if not is_stored():
                    _check_name(db, household_id, parents, request.name)
                    raise
        return _summary(db, household_id, request.id)


def get_parent(db: Connection, household_id: UUID, parent_id: UUID) -> ParentDetail:
    summary = _summary(db, household_id, parent_id)
    in_parent = in_household(products, household_id) & (products.c.parent_id == parent_id)
    ids = db.scalars(
        select(products.c.id).where(in_parent).order_by(products.c.created_at, products.c.id)
    ).all()
    last = find_events(
        db, household_id, events.c.product_id.in_(select(products.c.id).where(in_parent)), limit=1
    )
    return ParentDetail(
        parent=summary,
        products=get_products(db, household_id, ids),
        last_event=last[0] if last else None,
    )


def update_parent(
    db: Connection, household_id: UUID, parent_id: UUID, request: ParentUpdate
) -> ParentSummary:
    with transaction(db):
        _check_location(db, household_id, request.default_location_id)
        try:
            with db.begin_nested():
                db.execute(
                    update(parents)
                    .where(one(parents, household_id, parent_id))
                    .values(**_parent_values(request))
                )
        except IntegrityError:
            _check_name(db, household_id, parents, request.name)
            raise
        return _summary(db, household_id, parent_id)


def delete_parent(
    db: Connection, household_id: UUID, parent_id: UUID, product_count: int | None = None
) -> None:
    """With its products, or not at all. Sent again, nothing changes.

    ``product_count`` is how many products somebody was told about. With another number it is
    refused, so that nothing is deleted that they do not know of.
    """
    with transaction(db):
        # Also keeps others from putting another product into it.
        if not hold(db, parents, household_id, parent_id):
            if was_there(db, parents, household_id, parent_id):
                return
            raise TinkeeperError(ErrorCode.NOT_FOUND, "This parent product does not exist")
        in_parent = in_household(products, household_id) & (products.c.parent_id == parent_id)
        children = select(products.c.id).where(in_parent).with_for_update()
        ids = db.scalars(children).all()
        mark_deleted(db, household_id, ids)
        if product_count is not None and product_count != len(ids):
            raise TinkeeperError(ErrorCode.PRODUCTS_CHANGED, "It has other products by now")
        db.execute(
            update(parents)
            .where(one(parents, household_id, parent_id))
            .values(deleted_at=now(), default_location_id=None)
        )


def merge_parent(
    db: Connection, household_id: UUID, parent_id: UUID, request: ParentMerge
) -> ParentSummary:
    """Sent again, the parent product is gone already and nothing changes."""
    if parent_id == request.into_id:
        raise TinkeeperError(ErrorCode.INVALID_REQUEST, "These are the same parent product")
    with transaction(db):
        require_parent(db, household_id, request.into_id)
        into = _summary(db, household_id, request.into_id)
        source = db.execute(
            select(parents).where(one(parents, household_id, parent_id)).with_for_update()
        ).one_or_none()
        if source is None:
            return into
        in_parent = in_household(products, household_id) & (products.c.parent_id == parent_id)
        ids = db.scalars(select(products.c.id).where(in_parent)).all()
        for product in get_products(db, household_id, ids):
            # It is shown with its parent's name, which would change what it is.
            if product.info.name is None:
                rename_product(db, household_id, product.id, source.name)
        # Also those that were deleted, for their history
        db.execute(
            update(products)
            .where(ever_in_household(products, household_id), products.c.parent_id == parent_id)
            .values(parent_id=request.into_id)
            .execution_options(**WITH_DELETED)
        )
        if into.minimum is None and source.minimum_unit is not None:
            db.execute(
                update(parents)
                .where(one(parents, household_id, request.into_id))
                .values(minimum_value=source.minimum_value, minimum_unit=source.minimum_unit)
            )
        db.execute(delete(parents).where(one(parents, household_id, parent_id)))
        return _summary(db, household_id, request.into_id)


def _parent_values(request: ParentCreate | ParentUpdate) -> dict[str, Any]:
    values: dict[str, Any] = {
        "name": request.name,
        "name_key": request.name.casefold(),
        "default_location_id": request.default_location_id,
        "asks_for_expiry": request.asks_for_expiry,
        "minimum_value": request.minimum.value if request.minimum else None,
        "minimum_unit": request.minimum.unit.value if request.minimum else None,
    }
    # Older apps do not send it and must not reset it.
    if request.asks_for_weight is not None:
        values["asks_for_weight"] = request.asks_for_weight
    return values


def _shelves(
    db: Connection, household_id: UUID, condition: ColumnElement[bool]
) -> list[tuple[ParentSummary, list[Product]]]:
    """Parents by name, each with all its products. The number of queries is fixed."""
    condition = in_household(parents, household_id) & condition
    rows = db.execute(select(parents).where(condition)).all()
    ids = db.scalars(
        select(products.c.id)
        .join_from(products, parents)
        .where(condition, in_household(products, household_id))
        .order_by(products.c.created_at, products.c.id)
    ).all()
    products_of: defaultdict[UUID, list[Product]] = defaultdict(list)
    for product in get_products(db, household_id, ids):
        products_of[product.parent.id].append(product)

    result: list[tuple[ParentSummary, list[Product]]] = []
    for row in sorted(rows, key=lambda row: fold(row.name)):
        children = [product for product in products_of[row.id] if product.count]
        count = sum(product.count for product in children)
        minimum = held_amount = missing = None
        uncounted = 0
        if row.minimum_unit is not None:
            minimum = Minimum(value=row.minimum_value, unit=row.minimum_unit)
            amounts = [(lot, _amount(p, lot, minimum.unit)) for p in children for lot in p.lots]
            held_amount = sum(lot.count * amount for lot, amount in amounts)
            uncounted = sum(lot.count for lot, amount in amounts if not amount)
            # Sizes are not always exact in binary, such as three times 0.1 g.
            if (lacking := minimum.value - held_amount) > 1e-6:
                missing = _missing(children or products_of[row.id], row.id, minimum.unit, lacking)
        held = [lot for product in children for lot in product.lots]
        summary = ParentSummary(
            id=row.id,
            name=row.name,
            count=count,
            product_count=len(products_of[row.id]),
            minimum=minimum,
            held=held_amount,
            uncounted=uncounted,
            total=_total(children),
            is_low=missing is not None,
            default_location_id=row.default_location_id,
            asks_for_expiry=row.asks_for_expiry,
            asks_for_weight=row.asks_for_weight,
            location_ids=sorted({lot.location_id for lot in held}),
            next_expiry=min((lot.expires_on for lot in held if lot.expires_on), default=None),
            packages=[_package(product, product.count) for product in children],
            missing=missing,
        )
        result.append((summary, products_of[row.id]))
    return result


def _amount(product: Product, lot: Lot | None, unit: MinimumUnit) -> float:
    """What one item counts towards a minimum. Zero if it cannot be counted."""
    if unit == MinimumUnit.ITEMS:
        return 1
    if unit == MinimumUnit.GRAM and lot and lot.weight:
        return lot.weight
    size = product.info.size
    return size.value if size and size.unit.value == unit.value else 0


def _usual_amount(product: Product, unit: MinimumUnit) -> float:
    """The average of the items at home that count, because their weights can differ."""
    counted = [(lot, amount) for lot in product.lots if (amount := _amount(product, lot, unit))]
    if not counted:
        return _amount(product, None, unit)
    return sum(lot.count * amount for lot, amount in counted) / sum(lot.count for lot, _ in counted)


def _total(stocked: list[Product]) -> Size | None:
    """Only if it is known for every item, in the same unit."""
    value, units = 0.0, set[SizeUnit | None]()
    for product in stocked:
        for lot in product.lots:
            size = Size(value=lot.weight, unit=SizeUnit.GRAM) if lot.weight else product.info.size
            units.add(size.unit if size else None)
            value += lot.count * size.value if size else 0
    # Sizes have no upper limit, so their sum can be too large for a number.
    if len(units) != 1 or (unit := units.pop()) is None or not isfinite(value):
        return None
    return Size(value=value, unit=unit)


def _missing(
    candidates: list[Product], parent_id: UUID, unit: MinimumUnit, lacking: float
) -> Package:
    """As many of the last product as would fill up the minimum."""
    # Without any product, the parent's id still gives a stable look.
    model = next((p for p in reversed(candidates) if _usual_amount(p, unit)), None)
    if model is None:
        last = candidates[-1] if candidates else None
        count = ceil(lacking) if unit == MinimumUnit.ITEMS else 1
        if last is None:
            return Package(product_id=parent_id, shape=PackageShape.OTHER, count=count)
        return _package(last, count)
    # A tiny size next to a large minimum would give a number that no app can read.
    count = max(1, ceil(min(lacking / _usual_amount(model, unit), MOST_MISSING) - 1e-6))
    return _package(model, count)


def _summary(db: Connection, household_id: UUID, parent_id: UUID) -> ParentSummary:
    shelves = _shelves(db, household_id, parents.c.id == parent_id)
    if not shelves:
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This parent product does not exist")
    return shelves[0][0]


def _package(product: Product, count: int) -> Package:
    return Package(
        product_id=product.id, shape=_shape(product), look=product.info.look, count=count
    )


def _shape(product: Product) -> PackageShape:
    return product.info.shape or PackageShape.OTHER


def _check_location(db: Connection, household_id: UUID, location_id: UUID) -> None:
    if (
        db.execute(select(locations.c.id).where(one(locations, household_id, location_id))).first()
        is None
    ):
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This location does not exist")


def _check_name(db: Connection, household_id: UUID, table: Table, name: str) -> None:
    same = in_household(table, household_id) & (table.c.name_key == name.casefold())
    if db.execute(select(table.c.name_key).where(same)).first() is not None:
        raise TinkeeperError(ErrorCode.NAME_TAKEN, f"“{name}” exists already")


def _reused() -> NoReturn:
    raise TinkeeperError(ErrorCode.ID_REUSED, "This id was used for something else")


# Events


def record_event(
    db: Connection, household_id: UUID, user: User, request: EventRequest
) -> EventResult:
    def change() -> None:
        match request:
            case AddRequest():
                _add(
                    db,
                    household_id,
                    user,
                    request.id,
                    content,
                    product_id=request.product_id,
                    location_id=request.location_id,
                    expires_on=request.expires_on,
                    weight=request.weight,
                    count=request.count,
                    price=request.price,
                    receipt_line_id=request.receipt_line_id,
                )
            case TakeRequest():
                _change_lot(db, household_id, user, request, content, -request.count)
            case MoveRequest() | SetExpiryRequest() | SetWeightRequest():
                _transfer(db, household_id, user, request, content)
            case CorrectRequest():
                if request.delta == 0:
                    raise TinkeeperError(ErrorCode.INVALID_REQUEST, "The count is unchanged")
                _change_lot(db, household_id, user, request, content, request.delta)
            case UndoRequest():
                _undo(db, household_id, user, request, content)

    content = request.model_dump(mode="json")
    return _record_once(db, household_id, request.id, content, change)


def _record_once(
    db: Connection,
    household_id: UUID,
    event_id: UUID,
    content: dict[str, Any],
    change: Callable[[], None],
) -> EventResult:
    """Make a change that stores this event, unless it has been stored before."""
    with transaction(db):
        replayed = _is_stored(db, household_id, event_id, content)
        if not replayed:
            try:
                with db.begin_nested():
                    change()
            except IntegrityError, TinkeeperError:
                # The same request may have been handled at the same time.
                if not _is_stored(db, household_id, event_id, content):
                    raise
                replayed = True
        return _event_result(db, household_id, event_id, replayed=replayed)


def _is_stored(db: Connection, household_id: UUID, event_id: UUID, content: dict[str, Any]) -> bool:
    row = db.execute(
        select(events.c.request).where(one(events, household_id, event_id))
    ).one_or_none()
    if row is None:
        return False
    if _without_nulls(row.request) != _without_nulls(content):
        _reused()
    return True


def _without_nulls(content: dict[str, Any]) -> dict[str, Any]:
    return {key: value for key, value in content.items() if value is not None}


def _store_event(
    db: Connection,
    household_id: UUID,
    user: User,
    event_id: UUID,
    kind: EventType,
    product_id: UUID,
    content: dict[str, Any],
    changes: dict[UUID, int],
    undoes: UUID | None = None,
    price: Price | None = None,
    receipt_line_id: UUID | None = None,
) -> None:
    db.execute(
        insert(events).values(
            household_id=household_id,
            id=event_id,
            type=kind.value,
            product_id=product_id,
            user_id=user.id,
            undoes=undoes,
            request=content,
            price=price.value if price else None,
            currency=price.currency if price else None,
            receipt_line_id=receipt_line_id,
            created_at=now(),
        )
    )
    db.execute(
        insert(event_changes),
        [
            {"household_id": household_id, "event_id": event_id, "lot_id": lot, "delta": delta}
            for lot, delta in changes.items()
        ],
    )


def _add(
    db: Connection,
    household_id: UUID,
    user: User,
    event_id: UUID,
    content: dict[str, Any],
    *,
    product_id: UUID,
    location_id: UUID,
    expires_on: date | None,
    weight: int | None,
    count: int,
    price: Price | None = None,
    receipt_line_id: UUID | None = None,
) -> None:
    require_product(db, household_id, product_id)
    _check_location(db, household_id, location_id)
    lot = _put(db, household_id, product_id, location_id, expires_on, weight, count)
    _store_event(
        db,
        household_id,
        user,
        event_id,
        EventType.ADD,
        product_id,
        content,
        {lot: count},
        price=price,
        receipt_line_id=receipt_line_id,
    )
    if receipt_line_id is not None:
        put_in_receipt_line(db, household_id, receipt_line_id, event_id, product_id)


def put_in_receipt_line(
    db: Connection, household_id: UUID, line_id: UUID, event_id: UUID, product_id: UUID
) -> None:
    """The line of a receipt is done with this "add", in its transaction, and leads to this
    product the next time. See "Receipts" in docs/design.md."""
    line = db.execute(
        select(receipt_lines.c.text, receipts.c.chain)
        .join(
            receipts,
            (receipts.c.household_id == receipt_lines.c.household_id)
            & (receipts.c.id == receipt_lines.c.receipt_id),
        )
        .where(
            one(receipt_lines, household_id, line_id),
            in_household(receipts, household_id),
            receipt_lines.c.kind == "item",
        )
    ).one_or_none()
    if line is None:
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This line of a receipt does not exist")
    marked = db.execute(
        update(receipt_lines)
        .where(
            one(receipt_lines, household_id, line_id),
            receipt_lines.c.event_id.is_(None),
            ~receipt_lines.c.not_food,
        )
        .values(event_id=event_id)
    )
    if marked.rowcount != 1:
        raise TinkeeperError(ErrorCode.LINE_DONE, "This line was put in or left out already")
    key = link_key(line.chain or "", line.text)
    this = in_household(receipt_links, household_id) & (receipt_links.c.key == key)
    values = {"product_id": product_id, "updated_at": now()}
    if db.execute(update(receipt_links).where(this).values(values)).rowcount == 0:
        try:
            with db.begin_nested():
                db.execute(
                    insert(receipt_links).values(household_id=household_id, key=key, **values)
                )
        except IntegrityError:
            # Someone else has just made it.
            db.execute(update(receipt_links).where(this).values(values))


def reopen_receipt_line(db: Connection, household_id: UUID, event_id: UUID) -> None:
    """Undoing the "add" of a line opens it again. The link it made stays."""
    put_in = in_household(receipt_lines, household_id) & (receipt_lines.c.event_id == event_id)
    db.execute(update(receipt_lines).where(put_in).values(event_id=None))


def _put(
    db: Connection,
    household_id: UUID,
    product_id: UUID,
    location_id: UUID,
    expires_on: date | None,
    weight: int | None,
    count: int,
) -> UUID:
    """Increases the lot, or creates it. Returns its id."""
    this_id = id_of_lot(product_id, location_id, expires_on, weight)

    def increase() -> bool:
        return _change_count(db, household_id, this_id, count)

    if not increase():
        try:
            with db.begin_nested():
                db.execute(
                    insert(lots).values(
                        household_id=household_id,
                        id=this_id,
                        product_id=product_id,
                        location_id=location_id,
                        expires_on=expires_on,
                        weight=weight or 0,
                        count=count,
                    )
                )
        except IntegrityError:
            # Someone else has just created it.
            if not increase():
                raise
    return this_id


def _transfer(
    db: Connection,
    household_id: UUID,
    user: User,
    request: MoveRequest | SetExpiryRequest | SetWeightRequest,
    content: dict[str, Any],
) -> None:
    """From one lot into the one with the other location, date or weight."""
    lot = _lot(db, household_id, request.lot_id)
    location_id, expires_on, weight = lot.location_id, lot.expires_on, lot.weight or None
    if isinstance(request, MoveRequest):
        location_id = request.location_id
        _check_location(db, household_id, location_id)
        if lot.location_id == location_id:
            raise TinkeeperError(ErrorCode.INVALID_REQUEST, "It is there already")
    elif isinstance(request, SetExpiryRequest):
        expires_on = request.expires_on
        if lot.expires_on == expires_on:
            raise TinkeeperError(ErrorCode.INVALID_REQUEST, "It has this date already")
    else:
        if request.weight == weight:
            raise TinkeeperError(ErrorCode.INVALID_REQUEST, "It has this weight already")
        weight = request.weight
    if not _change_count(db, household_id, lot.id, -request.count):
        raise TinkeeperError(ErrorCode.NOT_ENOUGH_STOCK, "There are not that many left")
    target = _put(db, household_id, lot.product_id, location_id, expires_on, weight, request.count)
    changes = {lot.id: -request.count, target: request.count}
    kind = EventType(request.type)
    _store_event(db, household_id, user, request.id, kind, lot.product_id, content, changes)


def _change_lot(
    db: Connection,
    household_id: UUID,
    user: User,
    request: TakeRequest | CorrectRequest,
    content: dict[str, Any],
    delta: int,
) -> None:
    lot = _lot(db, household_id, request.lot_id)
    if not _change_count(db, household_id, lot.id, delta):
        raise TinkeeperError(ErrorCode.NOT_ENOUGH_STOCK, "There are not that many left")
    kind = EventType(request.type)
    _store_event(db, household_id, user, request.id, kind, lot.product_id, content, {lot.id: delta})


def _undo(
    db: Connection, household_id: UUID, user: User, request: UndoRequest, content: dict[str, Any]
) -> None:
    def check_not_undone() -> None:
        undoing = in_household(events, household_id) & (events.c.undoes == request.event_id)
        if db.execute(select(events.c.id).where(undoing)).first():
            raise TinkeeperError(ErrorCode.ALREADY_UNDONE, "This was undone already")

    event = db.execute(
        select(events).where(one(events, household_id, request.event_id))
    ).one_or_none()
    if event is None:
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This change does not exist")
    if event.type == EventType.UNDO:
        raise TinkeeperError(ErrorCode.CANNOT_UNDO, "An undo cannot be undone")
    if not hold(db, products, household_id, event.product_id):
        raise TinkeeperError(ErrorCode.CANNOT_UNDO, "This product was deleted")
    check_not_undone()
    changes = {
        row.lot_id: -row.delta
        for row in db.execute(
            select(event_changes)
            .where(in_household(event_changes, household_id), event_changes.c.event_id == event.id)
            .order_by(event_changes.c.lot_id)
        )
    }
    for lot_id, delta in changes.items():
        if not _change_count(db, household_id, lot_id, delta):
            raise TinkeeperError(ErrorCode.CANNOT_UNDO, "Some of these items are gone already")
    try:
        with db.begin_nested():
            _store_event(
                db,
                household_id,
                user,
                request.id,
                EventType.UNDO,
                event.product_id,
                content,
                changes,
                event.id,
            )
    except IntegrityError:
        # A resend violates the same constraint and must not be reported as an error.
        if not _is_stored(db, household_id, request.id, content):
            check_not_undone()
        raise
    # What was sorted out waits in the inbox again, so that nobody has to scan it again.
    resolved = in_household(inbox, household_id) & (inbox.c.event_id == event.id)
    db.execute(update(inbox).where(resolved).values(event_id=None))
    reopen_receipt_line(db, household_id, event.id)


def _change_count(db: Connection, household_id: UUID, lot_id: UUID, delta: int) -> bool:
    """Whether the lot held enough. If not, nothing was changed."""
    changed = db.execute(
        update(lots)
        .where(one(lots, household_id, lot_id), lots.c.count + delta >= 0)
        .values(count=lots.c.count + delta)
    )
    return changed.rowcount == 1


def _lot(db: Connection, household_id: UUID, lot_id: UUID) -> Row[Any]:
    """Not one of a deleted product, which are all empty and have to stay so."""
    lot = db.execute(select(lots).where(one(lots, household_id, lot_id))).one_or_none()
    if lot is None or not hold(db, products, household_id, lot.product_id):
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This item does not exist")
    return lot


def get_lot(db: Connection, household_id: UUID, lot_id: UUID) -> tuple[Lot, Product]:
    """Also if it is empty by now."""
    row = db.execute(select(lots).where(one(lots, household_id, lot_id))).one_or_none()
    if row is None:
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This item does not exist")
    return to_lot(row), get_products(db, household_id, [row.product_id])[0]


def _event_result(
    db: Connection, household_id: UUID, event_id: UUID, *, replayed: bool
) -> EventResult:
    (event,) = find_events(db, household_id, events.c.id == event_id, limit=1)
    changed = [
        to_lot(row)
        for row in db.execute(
            select(lots)
            .join_from(lots, event_changes)
            .where(in_household(event_changes, household_id), event_changes.c.event_id == event_id)
            .order_by(lots.c.id)
        )
    ]
    return EventResult(
        event=event,
        replayed=replayed,
        lots=changed,
        parent=_deleted_summary(event.parent, changed[0].location_id)
        if event.parent_deleted
        else _summary(db, household_id, event.parent.id),
    )


def _deleted_summary(parent: ParentRef, location_id: UUID) -> ParentSummary:
    """For an event that is sent again after its parent product was deleted. It was stored, so
    that is no error."""
    return ParentSummary(
        id=parent.id,
        name=parent.name,
        count=0,
        product_count=0,
        minimum=None,
        held=None,
        uncounted=0,
        total=None,
        is_low=False,
        default_location_id=location_id,
        asks_for_expiry=False,
        asks_for_weight=False,
        location_ids=[],
        next_expiry=None,
        packages=[],
        missing=None,
    )


def find_events(
    db: Connection, household_id: UUID, condition: ColumnElement[bool] | None, limit: int
) -> list[Event]:
    """Newest first. Also those of deleted products, which nothing else shows."""
    undo, undone = events.alias("undo"), events.alias("undone")
    delta = (
        select(func.coalesce(func.sum(event_changes.c.delta), 0))
        .where(
            event_changes.c.household_id == events.c.household_id,
            event_changes.c.event_id == events.c.id,
        )
        .scalar_subquery()
    )
    query = (
        select(
            events.c.id,
            events.c.type,
            events.c.product_id,
            events.c.created_at,
            events.c.undoes,
            users.c.name.label("user_name"),
            undo.c.id.label("undone_by"),
            func.coalesce(undone.c.type, events.c.type).label("kind"),
            delta.label("delta"),
            parents.c.deleted_at.is_not(None).label("parent_deleted"),
        )
        .join_from(events, users)
        .join(products)
        .join(parents)
        .outerjoin(
            undo, (undo.c.household_id == events.c.household_id) & (undo.c.undoes == events.c.id)
        )
        .outerjoin(
            undone,
            (undone.c.household_id == events.c.household_id) & (undone.c.id == events.c.undoes),
        )
        .where(in_household(events, household_id))
        .order_by(events.c.seq.desc())
        .limit(limit)
        .execution_options(**WITH_DELETED)
    )
    if condition is not None:
        query = query.where(condition)
    rows = db.execute(query).all()
    product_of = {
        product.id: product
        for product in get_products(
            db, household_id, list({row.product_id for row in rows}), with_deleted=True
        )
    }
    # Two lots change if items get another location, date or weight. The positive change says
    # what they have now. All other events only change one lot.
    transfers = (EventType.MOVE, EventType.SET_EXPIRY, EventType.SET_WEIGHT)
    kind_of = {row.id: EventType(row.kind) for row in rows}
    lot_of = {
        row.event_id: row
        for row in db.execute(
            select(
                event_changes.c.event_id,
                event_changes.c.delta,
                locations.c.name,
                lots.c.expires_on,
                lots.c.weight,
            )
            .join_from(event_changes, lots)
            .join(locations)
            .where(
                in_household(event_changes, household_id),
                event_changes.c.event_id.in_(kind_of),
            )
        )
        if row.delta > 0 or kind_of[row.event_id] not in transfers
    }
    moved_of = {
        event_id: Moved(count=lot.delta, location=lot.name)
        for event_id, lot in lot_of.items()
        if kind_of[event_id] == EventType.MOVE
    }
    dated_of = {
        event_id: Dated(count=lot.delta, expires_on=lot.expires_on)
        for event_id, lot in lot_of.items()
        if kind_of[event_id] == EventType.SET_EXPIRY
    }
    weighed_of = {
        event_id: Weighed(count=lot.delta, weight=lot.weight or None)
        for event_id, lot in lot_of.items()
        if kind_of[event_id] == EventType.SET_WEIGHT
    }
    weight_of = {
        event_id: lot.weight or None
        for event_id, lot in lot_of.items()
        if kind_of[event_id] not in transfers
    }
    return [
        Event(
            id=row.id,
            type=EventType(row.type),
            product_id=row.product_id,
            product_name=full_name(product_of[row.product_id]),
            parent=product_of[row.product_id].parent,
            parent_deleted=row.parent_deleted,
            delta=row.delta,
            moved=moved_of.get(row.id),
            dated=dated_of.get(row.id),
            weighed=weighed_of.get(row.id),
            weight=weight_of.get(row.id),
            user_name=row.user_name,
            created_at=row.created_at,
            undoes=row.undoes,
            undone_by=row.undone_by,
        )
        for row in rows
    ]


def find_change(db: Connection, household_id: UUID, event_id: UUID) -> Event | None:
    found = find_events(db, household_id, events.c.id == event_id, limit=1)
    return found[0] if found else None


def full_name(product: Product) -> str:
    """With the brand in front, unless the name starts with it already."""
    name, brand = product.display_name, product.info.brand
    if brand is None or name.casefold().startswith(brand.casefold()):
        return name
    return f"{brand} {name}"


def get_history(db: Connection, household_id: UUID, before: UUID | None, limit: int) -> History:
    condition = None
    if before is not None:
        seq = db.execute(
            select(events.c.seq).where(one(events, household_id, before))
        ).scalar_one_or_none()
        if seq is None:
            raise TinkeeperError(ErrorCode.NOT_FOUND, "This change does not exist")
        condition = events.c.seq < seq
    found = find_events(db, household_id, condition, limit + 1)
    page = found[:limit]
    return History(events=page, next_before=page[-1].id if len(found) > limit else None)


# Inbox


def list_inbox(db: Connection, household_id: UUID) -> list[InboxItem]:
    """Oldest first."""
    return _inbox_items(db, household_id, _WAITING)


def get_inbox_item(db: Connection, household_id: UUID, item_id: UUID) -> InboxItem:
    """Also if it was sorted out or discarded by now."""
    found = _inbox_items(db, household_id, inbox.c.id == item_id)
    if not found:
        _no_inbox_item()
    return found[0]


def add_to_inbox(db: Connection, household_id: UUID, user: User, request: InboxCreate) -> InboxItem:
    code = barcode_rules.normalise(request.code)
    if barcode_rules.is_shop_internal(code):
        raise TinkeeperError(
            ErrorCode.INVALID_BARCODE, "This barcode only means something in one shop"
        )
    values: dict[str, Any] = {
        "code": code,
        "scans": request.scans,
        "location_id": request.location_id,
        "expires_on": request.expires_on,
    }

    def is_stored() -> bool:
        found = db.execute(select(inbox).where(one(inbox, household_id, request.id)))
        row = found.mappings().one_or_none()
        if row is not None and any(row[key] != value for key, value in values.items()):
            _reused()
        return row is not None

    with transaction(db):
        if not is_stored():
            if request.location_id is not None:
                _check_location(db, household_id, request.location_id)
            try:
                with db.begin_nested():
                    db.execute(
                        insert(inbox).values(
                            household_id=household_id,
                            id=request.id,
                            user_id=user.id,
                            created_at=now(),
                            **values,
                        )
                    )
            except IntegrityError:
                if not is_stored():
                    raise
        (item,) = _inbox_items(db, household_id, inbox.c.id == request.id)
        return item


def resolve_inbox_item(
    db: Connection, household_id: UUID, user: User, item_id: UUID, request: InboxResolve
) -> EventResult:
    def change() -> None:
        item = db.execute(select(inbox).where(one(inbox, household_id, item_id))).one_or_none()
        if item is None:
            _no_inbox_item()
        if item.event_id is not None or item.discarded_at is not None:
            _already_resolved()
        require_product(db, household_id, request.product_id)
        items_per_scan = db.execute(
            select(barcodes.c.items_per_scan).where(
                in_household(barcodes, household_id),
                barcodes.c.code == item.code,
                barcodes.c.product_id == request.product_id,
            )
        ).scalar_one_or_none()
        if items_per_scan is None:
            raise TinkeeperError(
                ErrorCode.INVALID_REQUEST, "The product does not have this barcode"
            )
        _add(
            db,
            household_id,
            user,
            request.event_id,
            content,
            product_id=request.product_id,
            location_id=request.location_id,
            expires_on=request.expires_on,
            weight=request.weight,
            count=item.scans * items_per_scan,
        )
        marked = db.execute(
            update(inbox)
            .where(one(inbox, household_id, item_id), _WAITING)
            .values(event_id=request.event_id)
        )
        if marked.rowcount != 1:
            _already_resolved()

    # Kept apart from a plain "add" with the same id.
    content = {
        "type": "resolve",
        "inbox_item_id": str(item_id),
        **request.model_dump(mode="json"),
    }
    return _record_once(db, household_id, request.event_id, content, change)


def discard_inbox_item(db: Connection, household_id: UUID, item_id: UUID) -> None:
    with transaction(db):
        discarded = db.execute(
            update(inbox)
            .where(one(inbox, household_id, item_id), _WAITING)
            .values(discarded_at=now())
        )
        if discarded.rowcount == 1:
            return
        item = db.execute(select(inbox).where(one(inbox, household_id, item_id))).one_or_none()
        if item is None:
            _no_inbox_item()
        if item.event_id is not None:
            _already_resolved()


def _inbox_items(
    db: Connection, household_id: UUID, condition: ColumnElement[bool]
) -> list[InboxItem]:
    rows = db.execute(
        select(inbox, users.c.name.label("user_name"))
        .join_from(inbox, users)
        .where(in_household(inbox, household_id), condition)
        .order_by(inbox.c.created_at, inbox.c.id)
    ).all()
    info_of = stored_info(db, {row.code for row in rows})
    return [
        InboxItem(
            id=row.id,
            code=row.code,
            scans=row.scans,
            location_id=row.location_id,
            expires_on=row.expires_on,
            info=info_of.get(row.code),
            user_name=row.user_name,
            created_at=row.created_at,
        )
        for row in rows
    ]


def _no_inbox_item() -> NoReturn:
    raise TinkeeperError(ErrorCode.NOT_FOUND, "This inbox item does not exist")


def _already_resolved() -> NoReturn:
    raise TinkeeperError(ErrorCode.ALREADY_RESOLVED, "Someone has sorted this out already")

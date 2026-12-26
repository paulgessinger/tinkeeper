"""Receipts as the household keeps them, see "Receipts" in ``docs/design.md``.

The phone sends what it read; this stores it, matches the open lines with ``receipts.match``
each time a receipt is shown, and puts lines in as "add" events. Marking a line as put in, and
opening it again on undo, belongs to the event: ``receipt_marks``.
"""

import json
from collections.abc import Sequence
from datetime import date
from typing import Any
from uuid import UUID

from sqlalchemy import Connection, Row, func, insert, select, update
from sqlalchemy.exc import IntegrityError

from tinkeeper import offcopy, openfoodfacts, receipts
from tinkeeper.barcodes import is_shop_internal, normalise
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import all_or_nothing, transaction
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.models import (
    AddRequest,
    Barcode,
    BarcodeLookup,
    FoundProduct,
    LookupStatus,
    MatchLevel,
    Price,
    Product,
    ProductCreate,
    ProductInfo,
    ReceiptCandidate,
    ReceiptCreate,
    ReceiptDetail,
    ReceiptLineDetail,
    ReceiptLineKind,
    ReceiptLineState,
    ReceiptPutIn,
    ReceiptSummary,
    User,
)
from tinkeeper.products import all_product_ids, create_product, get_products, update_record
from tinkeeper.rules import household
from tinkeeper.schema import (
    events,
    in_household,
    one,
    receipt_lines,
    receipt_links,
)
from tinkeeper.schema import (
    receipts as receipts_table,
)
from tinkeeper.stock import record_event


def read_receipt(
    db: Connection, household_id: UUID, user: User, settings: Settings, request: ReceiptCreate
) -> ReceiptDetail:
    """Stores it, unless it was sent before, maybe with another id."""
    key = same_key(request.chain, request.date, request.time, request.number)
    with transaction(db):
        stored = _stored_id(db, household_id, request.id, key)
        if stored is None:
            try:
                with db.begin_nested():
                    _store(db, household_id, user, request, key)
            except IntegrityError:
                # Someone sent the same receipt at the same time.
                stored = _stored_id(db, household_id, request.id, key)
                if stored is None:
                    raise TinkeeperError(
                        ErrorCode.ID_REUSED, "A line of another receipt has this id"
                    ) from None
    return get_receipt(
        db, household_id, settings, stored or request.id, already_read=stored is not None
    )


def same_key(
    chain: str | None, day: date | None, time: str | None, number: str | None
) -> str | None:
    parts = (chain, day, time, number)
    if any(part is None for part in parts):
        return None
    return "/".join(str(part) for part in parts)


def _stored_id(
    db: Connection, household_id: UUID, receipt_id: UUID, key: str | None
) -> UUID | None:
    here = in_household(receipts_table, household_id)
    same = receipts_table.c.id == receipt_id
    if key is not None:
        same |= receipts_table.c.same_key == key
    return db.scalar(select(receipts_table.c.id).where(here, same).limit(1))


def _store(
    db: Connection, household_id: UUID, user: User, request: ReceiptCreate, key: str | None
) -> None:
    db.execute(
        insert(receipts_table).values(
            household_id=household_id,
            id=request.id,
            chain=request.chain,
            date=request.date,
            time=request.time,
            number=request.number,
            same_key=key,
            currency=request.currency,
            total=request.total,
            user_id=user.id,
            created_at=now(),
        )
    )
    db.execute(
        insert(receipt_lines),
        [
            {
                "household_id": household_id,
                "id": line.id,
                "receipt_id": request.id,
                "position": position,
                "kind": line.kind,
                "text": line.text,
                "amount": line.amount,
                "count": line.count,
                "count_from_deposit": line.count_from_deposit,
                "unit_price": line.unit_price,
                "grams": line.grams,
                "deposit": line.deposit,
                "discount": line.discount,
                "not_food": False,
                "event_id": None,
            }
            for position, line in enumerate(request.lines)
        ],
    )


def get_receipt(
    db: Connection,
    household_id: UUID,
    settings: Settings,
    receipt_id: UUID,
    *,
    already_read: bool = False,
) -> ReceiptDetail:
    """As it is now. The open lines are matched again: the household may have more products."""
    receipt = _receipt(db, household_id, receipt_id)
    rows = db.execute(
        # `row.count` would be a method of the row.
        select(receipt_lines, receipt_lines.c.count.label("line_count"), events.c.product_id)
        .outerjoin(
            events,
            (events.c.household_id == receipt_lines.c.household_id)
            & (events.c.id == receipt_lines.c.event_id),
        )
        .where(
            in_household(receipt_lines, household_id),
            receipt_lines.c.receipt_id == receipt_id,
        )
        .order_by(receipt_lines.c.position)
    ).all()
    matching = _Matching(db, household_id, settings, receipt.chain or "")
    lines = [_line(row, matching) for row in rows]
    total = receipt.total
    return ReceiptDetail(
        id=receipt.id,
        chain=receipt.chain,
        date=receipt.date,
        time=receipt.time,
        number=receipt.number,
        currency=receipt.currency,
        total=total,
        already_read=already_read,
        adds_up=None if total is None else total == sum(r.amount + r.deposit for r in rows),
        lines=lines,
    )


def list_open(db: Connection, household_id: UUID) -> list[ReceiptSummary]:
    """Receipts with lines still to put in, newest first."""
    is_open = (
        (receipt_lines.c.kind == ReceiptLineKind.ITEM)
        & receipt_lines.c.event_id.is_(None)
        & ~receipt_lines.c.not_food
    )
    open_count = func.count().label("open_count")
    rows = db.execute(
        select(receipts_table, open_count)
        .join(
            receipt_lines,
            (receipt_lines.c.household_id == receipts_table.c.household_id)
            & (receipt_lines.c.receipt_id == receipts_table.c.id),
        )
        .where(
            in_household(receipts_table, household_id),
            in_household(receipt_lines, household_id),
            is_open,
        )
        .group_by(*receipts_table.c)
        .order_by(receipts_table.c.created_at.desc())
    ).all()
    return [
        ReceiptSummary(
            id=row.id,
            chain=row.chain,
            date=row.date,
            time=row.time,
            open_count=row.open_count,
            created_at=row.created_at,
        )
        for row in rows
    ]


def put_in(
    db: Connection,
    household_id: UUID,
    user: User,
    settings: Settings,
    receipt_id: UUID,
    request: ReceiptPutIn,
) -> ReceiptDetail:
    """Each line becomes one "add" with its price. All of them, or none."""
    receipt = _receipt(db, household_id, receipt_id)
    lines = {row.id: row for row in _lines(db, household_id, receipt_id)}
    for line in request.lines:
        if line.line_id not in lines:
            raise TinkeeperError(ErrorCode.NOT_FOUND, "This line of a receipt does not exist")
    # New products get what Open Food Facts knows, which may have to be asked first.
    codes = {line.line_id: normalise(line.code) for line in request.lines if line.code is not None}
    of_shops = offcopy.find(settings, [code for code in codes.values() if is_shop_internal(code)])
    for code in codes.values():
        if not is_shop_internal(code):
            update_record(db, household_id, settings, code)
    with all_or_nothing(db):
        for line in request.lines:
            printed = lines[line.line_id]
            if (code := codes.get(line.line_id)) is not None and line.parent_id is not None:
                new = ProductCreate(id=line.product_id, parent_id=line.parent_id)
                if not is_shop_internal(code):
                    new.barcode = Barcode(code=code)
                elif code in of_shops:
                    # Without a barcode nothing leads back to the record, so the product keeps it.
                    info = openfoodfacts.to_product_info(code, of_shops[code])
                    new.edits = _without_barcode(info, printed.grams is not None)
                create_product(db, household_id, new)
            record_event(
                db,
                household_id,
                user,
                AddRequest(
                    type="add",
                    id=line.event_id,
                    product_id=line.product_id,
                    location_id=line.location_id,
                    expires_on=line.expires_on,
                    weight=line.weight,
                    count=line.count,
                    price=price_of(printed.amount, line.count, receipt.currency),
                    receipt_line_id=line.line_id,
                ),
            )
    return get_receipt(db, household_id, settings, receipt_id)


def _without_barcode(info: ProductInfo, weighed: bool) -> ProductInfo:
    """What a product gets from a record whose barcode only means something in one shop. The size of
    weighed food is that of the package somebody scanned."""
    size = None if weighed else info.size
    return ProductInfo(name=info.name, brand=info.brand, size=size, shape=info.shape)


def price_of(amount: int, count: int, currency: str) -> Price | None:
    """Of one item, not rounded to cents, so that the amount of the line can be found again."""
    if amount <= 0:
        return None
    return Price(value=amount / 100 / count, currency=currency)


def set_not_food(
    db: Connection,
    household_id: UUID,
    settings: Settings,
    receipt_id: UUID,
    line_id: UUID,
    not_food: bool,
) -> ReceiptDetail:
    """Or back. A line that was put in stays put in: undoing its "add" opens it."""
    with transaction(db):
        _receipt(db, household_id, receipt_id)
        this = one(receipt_lines, household_id, line_id) & (
            receipt_lines.c.receipt_id == receipt_id
        )
        line = db.execute(select(receipt_lines.c.event_id).where(this)).one_or_none()
        if line is None:
            raise TinkeeperError(ErrorCode.NOT_FOUND, "This line of a receipt does not exist")
        changed = db.execute(
            update(receipt_lines)
            .where(this, receipt_lines.c.event_id.is_(None))
            .values(not_food=not_food)
        )
        if changed.rowcount != 1:
            raise TinkeeperError(ErrorCode.LINE_DONE, "This line was put in already")
    return get_receipt(db, household_id, settings, receipt_id)


def _receipt(db: Connection, household_id: UUID, receipt_id: UUID) -> Row[Any]:
    row = db.execute(
        select(receipts_table).where(one(receipts_table, household_id, receipt_id))
    ).one_or_none()
    if row is None:
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This receipt does not exist")
    return row


def _lines(db: Connection, household_id: UUID, receipt_id: UUID) -> Sequence[Row[Any]]:
    return db.execute(
        select(receipt_lines).where(
            in_household(receipt_lines, household_id), receipt_lines.c.receipt_id == receipt_id
        )
    ).all()


class _Matching:
    """What matching the lines of one receipt needs, read once."""

    def __init__(self, db: Connection, household_id: UUID, settings: Settings, chain: str) -> None:
        self.db = db
        self.household_id = household_id
        self.settings = settings
        self.chain = chain
        self._products: dict[UUID, Product] | None = None
        self._links: dict[str, UUID] | None = None

    @property
    def products(self) -> dict[UUID, Product]:
        """Only live ones, so that nothing deleted is offered."""
        if self._products is None:
            ids = all_product_ids(self.db, self.household_id)
            self._products = {p.id: p for p in get_products(self.db, self.household_id, ids)}
        return self._products

    @property
    def links(self) -> dict[str, UUID]:
        if self._links is None:
            rows = self.db.execute(
                select(receipt_links.c.key, receipt_links.c.product_id).where(
                    in_household(receipt_links, self.household_id)
                )
            )
            self._links = {row.key: row.product_id for row in rows}
        return self._links

    def match(self, text: str, weighed: bool) -> tuple[MatchLevel, list[ReceiptCandidate]]:
        found = receipts.match(
            text,
            self.chain,
            receipts.known(self.products.values()),
            self.links,
            receipts.searching_copy(self.settings, weighed),
        )
        new = [c.product.code for c in found.candidates if isinstance(c.product, receipts.Found)]
        records = offcopy.find(self.settings, new) if new else {}
        candidates: list[ReceiptCandidate] = []
        for candidate in found.candidates:
            match candidate.product:
                case receipts.Known(product_id=product_id):
                    candidates.append(
                        ReceiptCandidate(product=self.products[product_id], found=None)
                    )
                case receipts.Found(code=code) as copied:
                    info = (
                        openfoodfacts.to_product_info(code, records[code])
                        if code in records
                        else ProductInfo(name=copied.name, brand=copied.brand)
                    )
                    lookup = self._look_up(code, info)
                    if lookup.status == LookupStatus.KNOWN:
                        # The household has it, but under a name that was not found.
                        if lookup.product is not None and lookup.product.id in self.products:
                            product = self.products[lookup.product.id]
                            candidates.append(ReceiptCandidate(product=product, found=None))
                        continue
                    without_barcode = lookup.status == LookupStatus.SHOP_INTERNAL
                    new_product = FoundProduct(
                        code=code,
                        info=_without_barcode(info, weighed) if without_barcode else info,
                        suggested_parent=lookup.suggested_parent,
                        without_barcode=without_barcode,
                    )
                    candidates.append(ReceiptCandidate(product=None, found=new_product))
        level = MatchLevel(found.level.value)
        if not candidates:
            level = MatchLevel.UNKNOWN
        return level, candidates

    def _look_up(self, code: str, info: ProductInfo) -> BarcodeLookup:
        """As a scan would find it, with the parent product suggested the same way."""
        record = {"table": "record", "row": {"code": code, "info": info.model_dump(mode="json")}}
        home = household(self.db, self.household_id).with_rows(json.dumps([record]))
        return BarcodeLookup.model_validate_json(home.look_up(code))


def _line(row: Row[Any], matching: _Matching) -> ReceiptLineDetail:
    is_open = row.kind == ReceiptLineKind.ITEM and row.event_id is None and not row.not_food
    level, candidates = matching.match(row.text, row.grams is not None) if is_open else (None, [])
    if row.product_id in matching.products:
        # What it was put in as, for its name and drawing in the list.
        candidates = [ReceiptCandidate(product=matching.products[row.product_id], found=None)]
    state = (
        ReceiptLineState.PUT_IN
        if row.event_id is not None
        else ReceiptLineState.NOT_FOOD
        if row.not_food
        else None
    )
    return ReceiptLineDetail(
        id=row.id,
        kind=row.kind,
        text=row.text,
        amount=row.amount,
        count=row.line_count,
        count_from_deposit=row.count_from_deposit,
        unit_price=row.unit_price,
        grams=row.grams,
        deposit=row.deposit,
        discount=row.discount,
        state=state,
        level=level,
        candidates=candidates,
        product_id=row.product_id,
        event_id=row.event_id,
    )

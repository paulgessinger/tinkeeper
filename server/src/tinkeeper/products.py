"""Child products and their barcodes, and what Open Food Facts says about them.

What a change does, and how local edits and sources are merged, is decided by the rules, see
``rules.py``.
"""

import json
from collections.abc import Collection, Mapping, Sequence
from datetime import timedelta
from itertools import batched
from pathlib import Path
from typing import Any
from uuid import UUID

from sqlalchemy import Connection, Row, insert, select, update
from sqlalchemy.exc import IntegrityError
from tinkeeper_rules import Household

from tinkeeper import offcopy, openfoodfacts
from tinkeeper.barcodes import is_shop_internal, normalise
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import transaction
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.models import (
    Barcode,
    BarcodeLookup,
    LookupStatus,
    Product,
    ProductCreate,
    ProductInfo,
    ProductUpdate,
)
from tinkeeper.rules import change, household, records, touch_all_with
from tinkeeper.schema import source_records

# How long an answer of Open Food Facts is used before asking again.
RECORD_LIFETIME = timedelta(days=30)
NOT_FOUND_LIFETIME = timedelta(days=7)


def stored_info(db: Connection, codes: Collection[str]) -> dict[str, ProductInfo]:
    """What the stored source records say about barcodes, without asking a source."""
    rows = db.execute(
        select(source_records.c.code, source_records.c.payload).where(
            source_records.c.source == openfoodfacts.SOURCE,
            source_records.c.code.in_(codes),
            source_records.c.payload.is_not(None),
        )
    )
    return {row.code: openfoodfacts.to_product_info(row.code, row.payload) for row in rows}


def get_products(
    db: Connection, household_id: UUID, product_ids: Collection[UUID], *, with_deleted: bool = False
) -> list[Product]:
    """In the order given. Only reads what is stored here, never asks a source.

    Deleted ones do not exist, except for the history.
    """
    home = household(db, household_id)
    return [_product(home, product_id, with_deleted=with_deleted) for product_id in product_ids]


def _product(home: Household, product_id: UUID, *, with_deleted: bool = False) -> Product:
    product = home.product(str(product_id), with_deleted)
    if product is None:
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This product does not exist")
    return Product.model_validate_json(product)


def all_product_ids(db: Connection, household_id: UUID) -> Sequence[UUID]:
    return [UUID(product_id) for product_id in household(db, household_id).product_ids()]


def create_product(db: Connection, household_id: UUID, request: ProductCreate) -> Product:
    """Sent again, it returns the product as it is now. If it was deleted, it is not found."""
    content = {
        "type": "create_product",
        "product_id": request.id,
        **request.model_dump(mode="json", exclude={"id"}, exclude_none=True),
    }
    changed, _ = change(db, household_id, content)
    return _product(changed, request.id)


def update_product(
    db: Connection, household_id: UUID, product_id: UUID, request: ProductUpdate
) -> Product:
    content = {
        "type": "edit_product",
        "product_id": product_id,
        **request.model_dump(mode="json", exclude_none=True),
    }
    changed, _ = change(db, household_id, content)
    return _product(changed, product_id)


def delete_product(db: Connection, household_id: UUID, product_id: UUID) -> None:
    """Sent again, nothing changes."""
    change(db, household_id, {"type": "delete_product", "product_id": product_id})


def add_barcode(db: Connection, household_id: UUID, product_id: UUID, barcode: Barcode) -> Product:
    """Adding a barcode the product already has updates ``items_per_scan``."""
    content = {"type": "set_barcode", "product_id": product_id, **barcode.model_dump(mode="json")}
    changed, _ = change(db, household_id, content)
    return _product(changed, product_id)


def remove_barcode(db: Connection, household_id: UUID, product_id: UUID, code: str) -> None:
    """Sent again, nothing changes. The next barcode becomes the first one, if this was it."""
    change(db, household_id, {"type": "remove_barcode", "product_id": product_id, "code": code})


def look_up(db: Connection, household_id: UUID, settings: Settings, code: str) -> BarcodeLookup:
    """May ask Open Food Facts. Must not be called in a transaction, see ``_ask``."""
    code = normalise(code)
    if is_shop_internal(code):
        return _without_product(code, LookupStatus.SHOP_INTERNAL)
    if known := look_up_here(db, household_id, code):
        return known

    if not update_record(db, household_id, settings, code):
        return _without_product(code, LookupStatus.UNAVAILABLE)
    # Someone else may have created the product in the meantime, so this looks for one again.
    home = household(db, household_id).with_rows(json.dumps(records(db, [code])))
    return BarcodeLookup.model_validate_json(home.look_up(code))


def _without_product(code: str, status: LookupStatus) -> BarcodeLookup:
    return BarcodeLookup(
        code=code, status=status, items_per_scan=1, product=None, info=None, suggested_parent=None
    )


def look_up_here(db: Connection, household_id: UUID, code: str) -> BarcodeLookup | None:
    """The product that has this normalised barcode, without asking a source."""
    found = BarcodeLookup.model_validate_json(household(db, household_id).look_up(code))
    return found if found.status == LookupStatus.KNOWN else None


def update_record(db: Connection, household_id: UUID, settings: Settings, code: str) -> bool:
    """Look up a normalised code unless that was done lately. False if there is no answer now.

    Must not be called in a transaction, see ``_ask``.
    """
    record = _record(db, code)
    if (record is None or record.payload is None) and (copied := _copied(db, settings, code)):
        _store_copied(db, {code: copied})
        record = _record(db, code)
    if (
        record is None
        or now() - record.fetched_at
        >= (NOT_FOUND_LIFETIME if record.payload is None else RECORD_LIFETIME)
        or _lacks_original_name(record.payload)
    ):
        try:
            _ask(db, household_id, settings, code)
        except openfoodfacts.Unavailable:
            return record is not None and record.payload is not None
    return True


def use_copy(db: Connection, settings: Settings, codes: Collection[str]) -> None:
    """Records of many barcodes that nobody has asked about yet, only from the local copy."""
    known: set[str] = set()
    for some in batched(codes, 10_000, strict=False):
        this_source = source_records.c.source == openfoodfacts.SOURCE
        known |= set(
            db.scalars(
                select(source_records.c.code).where(this_source, source_records.c.code.in_(some))
            )
        )
    db.rollback()  # As in _ask: the copy can be busy
    if new := [code for code in codes if code not in known]:
        _store_copied(db, offcopy.find(settings, new))


def _lacks_original_name(payload: dict[str, Any] | None) -> bool:
    """Most records of the copy only have an English name, or what someone wrote in its place,
    such as "Do not add English". Only answers of the API contain the code."""
    return payload is not None and not payload.get("product_name") and "code" not in payload


def _record(db: Connection, code: str) -> Row[Any] | None:
    return db.execute(
        select(source_records).where(
            source_records.c.source == openfoodfacts.SOURCE, source_records.c.code == code
        )
    ).one_or_none()


def _copied(db: Connection, settings: Settings, code: str) -> dict[str, Any] | None:
    db.rollback()  # As in _ask: the copy can be busy
    return offcopy.find(settings, [code]).get(code)


def refresh_records(db: Connection, settings: Settings) -> None:
    """Take over what has changed in the local copy of Open Food Facts."""
    this_source = source_records.c.source == openfoodfacts.SOURCE
    codes = db.scalars(select(source_records.c.code).where(this_source)).all()
    db.rollback()
    _store_copied(db, offcopy.find(settings, codes))


def _store_copied(db: Connection, payloads: Mapping[str, dict[str, Any]]) -> None:
    """The copy has fewer fields than the API, so what only the API said is kept."""
    this_source = source_records.c.source == openfoodfacts.SOURCE
    changed: list[str] = []
    with transaction(db):
        for code, payload in payloads.items():
            record = _record(db, code)
            before: dict[str, Any] = (record.payload if record else None) or {}
            merged = before | payload
            if record is None or record.payload != merged:
                changed.append(code)
            if record is None:
                db.execute(
                    insert(source_records).values(
                        source=openfoodfacts.SOURCE, code=code, payload=merged, fetched_at=now()
                    )
                )
            else:
                db.execute(
                    update(source_records)
                    .where(this_source, source_records.c.code == code)
                    .values(payload=merged, fetched_at=now())
                )
        touch_all_with(db, changed)


def _ask(db: Connection, household_id: UUID, settings: Settings, code: str) -> None:
    """Ask Open Food Facts and store the answer."""
    db.rollback()  # Ends the snapshot, so that nothing is open while waiting
    contact = settings.openfoodfacts_contact
    _store_record(db, code, openfoodfacts.client.fetch(code, household_id, contact))


def _store_record(db: Connection, code: str, payload: dict[str, Any] | None) -> None:
    values: dict[str, Any] = {"fetched_at": now()}
    # Something that has disappeared upstream is still the same product here, so an old
    # record is kept.
    if payload is not None:
        values["payload"] = payload
    this = (source_records.c.source == openfoodfacts.SOURCE) & (source_records.c.code == code)
    refresh = update(source_records).where(this).values(values)
    with transaction(db):
        touch_all_with(db, [code])
        if db.execute(refresh).rowcount:
            return
        try:
            with db.begin_nested():
                db.execute(
                    insert(source_records).values(
                        {"source": openfoodfacts.SOURCE, "code": code, "payload": None} | values
                    )
                )
        except IntegrityError:
            db.execute(refresh)


def picture_file(db: Connection, household_id: UUID, settings: Settings, code: str) -> Path:
    """Fetched when first asked for, then kept.

    Looks the barcode up if necessary. If it only knew those that were looked up before, it
    would tell what other households have at home.
    """
    code = normalise(code)
    if not is_shop_internal(code):
        update_record(db, household_id, settings, code)
    record = _record(db, code)
    db.rollback()  # As in _ask
    if record is not None and record.payload is not None:
        path = openfoodfacts.client.fetch_picture(
            code, record.payload, settings.pictures_dir, settings.openfoodfacts_contact
        )
        if path:
            return path
    raise TinkeeperError(ErrorCode.NOT_FOUND, "There is no picture")

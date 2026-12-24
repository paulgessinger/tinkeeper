"""Child products: barcodes, local edits, and information merged from all sources."""

from collections import defaultdict
from collections.abc import Collection, Mapping, Sequence
from datetime import timedelta
from pathlib import Path
from typing import Any, NoReturn, cast
from uuid import UUID

from sqlalchemy import JSON, Connection, Row, Table, delete, func, insert, select, update
from sqlalchemy.exc import IntegrityError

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
    Lot,
    ParentRef,
    Product,
    ProductCreate,
    ProductField,
    ProductInfo,
    ProductUpdate,
)
from tinkeeper.packages import fits
from tinkeeper.schema import (
    WITH_DELETED,
    barcodes,
    ever_in_household,
    in_household,
    lots,
    one,
    parents,
    product_edits,
    products,
    source_records,
)

# How long an answer of Open Food Facts is used before asking again.
RECORD_LIFETIME = timedelta(days=30)
NOT_FOUND_LIFETIME = timedelta(days=7)


def merge(edits: Mapping[str, Any], sources: Sequence[ProductInfo]) -> ProductInfo:
    """Per field, the first that has it wins. An edit of ``None`` is deliberately empty."""
    values: dict[str, Any] = {}
    for field in ProductField:
        if field in edits:
            values[field] = edits[field]
        else:
            found = (getattr(source, field) for source in sources)
            values[field] = next((value for value in found if value is not None), None)
    return ProductInfo.model_validate(values)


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
    query = (
        select(products.c.id, products.c.parent_id, parents.c.name.label("parent_name"))
        .join_from(products, parents)
        .where(products.c.id.in_(product_ids))
    )
    if with_deleted:
        query = query.where(ever_in_household(products, household_id))
        query = query.execution_options(**WITH_DELETED)
    else:
        query = query.where(
            in_household(products, household_id), in_household(parents, household_id)
        )
    parent_of = {
        row.id: ParentRef(id=row.parent_id, name=row.parent_name) for row in db.execute(query)
    }
    barcodes_of: defaultdict[UUID, list[Barcode]] = defaultdict(list)
    for row in db.execute(
        select(barcodes)
        .where(in_household(barcodes, household_id), barcodes.c.product_id.in_(product_ids))
        .order_by(barcodes.c.product_id, barcodes.c.position)
    ):
        barcodes_of[row.product_id].append(
            Barcode(code=row.code, items_per_scan=row.items_per_scan)
        )
    lots_of: defaultdict[UUID, list[Lot]] = defaultdict(list)
    for row in db.execute(
        select(lots)
        .where(
            in_household(lots, household_id),
            lots.c.product_id.in_(product_ids),
            lots.c.count > 0,
        )
        .order_by(lots.c.expires_on.is_(None), lots.c.expires_on, lots.c.id)
    ):
        lots_of[row.product_id].append(to_lot(row))
    edits_of: defaultdict[UUID, dict[str, Any]] = defaultdict(dict)
    for row in db.execute(
        select(product_edits).where(
            in_household(product_edits, household_id), product_edits.c.product_id.in_(product_ids)
        )
    ):
        edits_of[row.product_id][row.field] = row.value
    source_of = stored_info(db, [codes[0].code for codes in barcodes_of.values()])

    result: list[Product] = []
    for product_id in product_ids:
        parent = parent_of.get(product_id)
        if parent is None:
            _no_product()
        codes = barcodes_of[product_id]
        source = source_of.get(codes[0].code) if codes else None
        edits = edits_of[product_id]
        info = merge(edits, [source] if source else [])
        if info.look and not fits(info.look, info.shape):
            info = info.model_copy(update={"look": None})
        result.append(
            Product(
                id=product_id,
                parent=parent,
                info=info,
                display_name=info.name or parent.name,
                edited_fields=[field for field in ProductField if field in edits],
                looked_up=source,
                barcodes=codes,
                count=sum(lot.count for lot in lots_of[product_id]),
                lots=lots_of[product_id],
            )
        )
    return result


def to_lot(row: Row[Any]) -> Lot:
    return Lot(
        id=row.id,
        product_id=row.product_id,
        location_id=row.location_id,
        expires_on=row.expires_on,
        weight=row.weight or None,
        count=cast(Any, row).count,  # Not the method of tuples
    )


def all_product_ids(db: Connection, household_id: UUID) -> Sequence[UUID]:
    return db.scalars(select(products.c.id).where(in_household(products, household_id))).all()


def create_product(db: Connection, household_id: UUID, request: ProductCreate) -> Product:
    edits = _edits(request.edits)
    barcode = _checked(request.barcode) if request.barcode else None
    with transaction(db):
        require_parent(db, household_id, request.parent_id)
        try:
            with db.begin_nested():
                db.execute(
                    insert(products).values(
                        household_id=household_id,
                        id=request.id,
                        parent_id=request.parent_id,
                        created_at=now(),
                    )
                )
        except IntegrityError:
            # Sent again. The product may have been changed since, so do not compare it. If it
            # was deleted, it is not found.
            return get_products(db, household_id, [request.id])[0]
        _store_edits(db, household_id, request.id, edits)
        if barcode:
            _store_barcode(db, household_id, request.id, barcode)
        return _without_wrong_look(db, household_id, request.id)


def update_product(
    db: Connection, household_id: UUID, product_id: UUID, request: ProductUpdate
) -> Product:
    edits = _edits(request.edits)
    clear, reset = set(request.clear), set(request.reset)
    if clear & reset or (clear | reset) & set(edits):
        raise TinkeeperError(
            ErrorCode.INVALID_REQUEST, "A field can only be set, cleared or reset, not several"
        )
    with transaction(db):
        require_product(db, household_id, product_id)
        if request.parent_id is not None:
            require_parent(db, household_id, request.parent_id)
            db.execute(
                update(products)
                .where(one(products, household_id, product_id))
                .values(parent_id=request.parent_id)
            )
        changed = [*edits, *clear, *reset]
        db.execute(
            delete(product_edits).where(
                in_household(product_edits, household_id),
                product_edits.c.product_id == product_id,
                product_edits.c.field.in_(changed),
            )
        )
        _store_edits(db, household_id, product_id, edits | dict.fromkeys(clear))
        return _without_wrong_look(db, household_id, product_id)


def _without_wrong_look(db: Connection, household_id: UUID, product_id: UUID) -> Product:
    """Within the caller's transaction. Drops a look that the shape does not have, so that it does
    not come back with a later shape."""
    product = get_products(db, household_id, [product_id])[0]
    if product.info.look or ProductField.LOOK not in product.edited_fields:
        return product
    db.execute(
        delete(product_edits).where(
            in_household(product_edits, household_id),
            product_edits.c.product_id == product_id,
            product_edits.c.field == ProductField.LOOK.value,
        )
    )
    return get_products(db, household_id, [product_id])[0]


def rename_product(db: Connection, household_id: UUID, product_id: UUID, name: str) -> None:
    """Within the caller's transaction."""
    _replace_edits(db, household_id, product_id, {ProductField.NAME.value: name})


def _replace_edits(
    db: Connection, household_id: UUID, product_id: UUID, edits: Mapping[str, Any]
) -> None:
    db.execute(
        delete(product_edits).where(
            in_household(product_edits, household_id),
            product_edits.c.product_id == product_id,
            product_edits.c.field.in_(edits),
        )
    )
    _store_edits(db, household_id, product_id, edits)


def delete_product(db: Connection, household_id: UUID, product_id: UUID) -> None:
    """Sent again, nothing changes."""
    with transaction(db):
        if hold(db, products, household_id, product_id):
            mark_deleted(db, household_id, [product_id])
        elif not was_there(db, products, household_id, product_id):
            _no_product()


def mark_deleted(db: Connection, household_id: UUID, product_ids: Collection[UUID]) -> None:
    """All of them or none, within the caller's transaction, which has to ``hold`` them.

    Lots and events refer to them, so they stay. Their barcodes are free again.
    """
    for product in get_products(db, household_id, product_ids):
        # What the history shows. The barcode's record is out of reach afterwards, and the
        # parent product can get another name.
        shown = {ProductField.NAME.value: product.display_name}
        if product.info.brand is not None:
            shown[ProductField.BRAND.value] = product.info.brand
        _replace_edits(db, household_id, product.id, shown)
    db.execute(
        delete(barcodes).where(
            in_household(barcodes, household_id), barcodes.c.product_id.in_(product_ids)
        )
    )
    at_home = select(lots.c.id).where(
        lots.c.household_id == products.c.household_id,
        lots.c.product_id == products.c.id,
        lots.c.count > 0,
    )
    deleted = db.execute(
        update(products)
        .where(
            in_household(products, household_id),
            products.c.id.in_(product_ids),
            ~at_home.exists(),
        )
        .values(deleted_at=now())
    )
    if deleted.rowcount != len(product_ids):
        raise TinkeeperError(ErrorCode.STILL_IN_STOCK, "There is still something of it at home")


def add_barcode(db: Connection, household_id: UUID, product_id: UUID, barcode: Barcode) -> Product:
    """Adding a barcode the product already has updates ``items_per_scan``."""
    barcode = _checked(barcode)
    with transaction(db):
        require_product(db, household_id, product_id)
        _store_barcode(db, household_id, product_id, barcode)
        return get_products(db, household_id, [product_id])[0]


def remove_barcode(db: Connection, household_id: UUID, product_id: UUID, code: str) -> None:
    """Sent again, nothing changes. The next barcode becomes the first one, if this was it."""
    with transaction(db):
        require_product(db, household_id, product_id)
        db.execute(
            delete(barcodes).where(
                in_household(barcodes, household_id),
                barcodes.c.product_id == product_id,
                barcodes.c.code == code,
            )
        )


def hold(db: Connection, table: Table, household_id: UUID, row_id: UUID) -> bool:
    """Whether this product or parent product exists. If so, nobody can delete it before the
    transaction ends, also with a database that allows several writers. SQLite ignores FOR
    UPDATE and does not need it."""
    this = select(table.c.id).where(one(table, household_id, row_id))
    return db.scalar(this.with_for_update()) is not None


def was_there(db: Connection, table: Table, household_id: UUID, row_id: UUID) -> bool:
    """Whether this product or parent product exists or was deleted."""
    this = select(table.c.id).where(ever_in_household(table, household_id), table.c.id == row_id)
    return db.scalar(this.execution_options(**WITH_DELETED)) is not None


def require_parent(db: Connection, household_id: UUID, parent_id: UUID) -> None:
    if not hold(db, parents, household_id, parent_id):
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This parent product does not exist")


def require_product(db: Connection, household_id: UUID, product_id: UUID) -> None:
    if not hold(db, products, household_id, product_id):
        _no_product()


def _no_product() -> NoReturn:
    raise TinkeeperError(ErrorCode.NOT_FOUND, "This product does not exist")


def _edits(info: ProductInfo) -> dict[str, Any]:
    """The fields that are set, as they are stored."""
    if info.picture is not None:
        raise TinkeeperError(ErrorCode.INVALID_REQUEST, "The picture cannot be edited")
    # Not in the model, which also has to read what was stored before.
    if info.size is not None and info.size.value < 0.001:
        raise TinkeeperError(ErrorCode.INVALID_REQUEST, "The size has to be at least 0.001 g or ml")
    return info.model_dump(mode="json", exclude_none=True)


def _store_edits(
    db: Connection, household_id: UUID, product_id: UUID, edits: Mapping[str, Any]
) -> None:
    for field, value in edits.items():
        db.execute(
            insert(product_edits).values(
                household_id=household_id,
                product_id=product_id,
                field=field,
                value=JSON.NULL if value is None else value,
            )
        )


def _checked(barcode: Barcode) -> Barcode:
    code = normalise(barcode.code)
    if is_shop_internal(code):
        raise TinkeeperError(
            ErrorCode.INVALID_BARCODE, "This barcode only means something in one shop"
        )
    return Barcode(code=code, items_per_scan=barcode.items_per_scan)


def _store_barcode(db: Connection, household_id: UUID, product_id: UUID, barcode: Barcode) -> None:
    owner = _owner(db, household_id, barcode.code)
    if owner is None:
        last = db.scalar(
            select(func.max(barcodes.c.position)).where(
                in_household(barcodes, household_id), barcodes.c.product_id == product_id
            )
        )
        try:
            with db.begin_nested():
                db.execute(
                    insert(barcodes).values(
                        household_id=household_id,
                        code=barcode.code,
                        product_id=product_id,
                        position=0 if last is None else last + 1,
                        items_per_scan=barcode.items_per_scan,
                    )
                )
            return
        except IntegrityError:
            owner = _owner(db, household_id, barcode.code)
            if owner is None:
                raise
    if owner != product_id:
        raise TinkeeperError(ErrorCode.BARCODE_TAKEN, "Another product has this barcode")
    db.execute(
        update(barcodes)
        .where(in_household(barcodes, household_id), barcodes.c.code == barcode.code)
        .values(items_per_scan=barcode.items_per_scan)
    )


def _owner(db: Connection, household_id: UUID, code: str) -> UUID | None:
    this = in_household(barcodes, household_id) & (barcodes.c.code == code)
    return db.scalar(select(barcodes.c.product_id).where(this))


def look_up(db: Connection, household_id: UUID, settings: Settings, code: str) -> BarcodeLookup:
    """May ask Open Food Facts. Must not be called in a transaction, see ``_ask``."""
    code = normalise(code)
    if is_shop_internal(code):
        return _lookup(code, LookupStatus.SHOP_INTERNAL)
    if known := look_up_here(db, household_id, code):
        return known

    if not update_record(db, household_id, settings, code):
        return _lookup(code, LookupStatus.UNAVAILABLE)
    # Someone else may have created the product in the meantime.
    if known := look_up_here(db, household_id, code):
        return known

    info = stored_info(db, [code]).get(code)
    if info is None or info == ProductInfo():
        return _lookup(code, LookupStatus.NOT_FOUND)
    return _lookup(
        code,
        LookupStatus.FOUND,
        info=info,
        suggested_parent=_suggest_parent(db, household_id, info),
    )


def _lookup(
    code: str,
    status: LookupStatus,
    *,
    items_per_scan: int = 1,
    product: Product | None = None,
    info: ProductInfo | None = None,
    suggested_parent: ParentRef | None = None,
) -> BarcodeLookup:
    return BarcodeLookup(
        code=code,
        status=status,
        items_per_scan=items_per_scan,
        product=product,
        info=info,
        suggested_parent=suggested_parent,
    )


def look_up_here(db: Connection, household_id: UUID, code: str) -> BarcodeLookup | None:
    """The product that has this normalised barcode, without asking a source."""
    owner = _owner(db, household_id, code)
    if owner is None:
        return None
    product = get_products(db, household_id, [owner])[0]
    items = next(b.items_per_scan for b in product.barcodes if b.code == code)
    return _lookup(code, LookupStatus.KNOWN, items_per_scan=items, product=product)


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
            _ask(db, household_id, code)
        except openfoodfacts.Unavailable:
            return record is not None and record.payload is not None
    return True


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
    with transaction(db):
        for code, payload in payloads.items():
            record = _record(db, code)
            if record is None:
                db.execute(
                    insert(source_records).values(
                        source=openfoodfacts.SOURCE, code=code, payload=payload, fetched_at=now()
                    )
                )
            else:
                db.execute(
                    update(source_records)
                    .where(this_source, source_records.c.code == code)
                    .values(payload=(record.payload or {}) | payload, fetched_at=now())
                )


def _ask(db: Connection, household_id: UUID, code: str) -> None:
    """Ask Open Food Facts and store the answer."""
    db.rollback()  # Ends the snapshot, so that nothing is open while waiting
    _store_record(db, code, openfoodfacts.client.fetch(code, household_id))


def _store_record(db: Connection, code: str, payload: dict[str, Any] | None) -> None:
    values: dict[str, Any] = {"fetched_at": now()}
    # Something that has disappeared upstream is still the same product here, so an old
    # record is kept.
    if payload is not None:
        values["payload"] = payload
    this = (source_records.c.source == openfoodfacts.SOURCE) & (source_records.c.code == code)
    change = update(source_records).where(this).values(values)
    with transaction(db):
        if db.execute(change).rowcount:
            return
        try:
            with db.begin_nested():
                db.execute(
                    insert(source_records).values(
                        {"source": openfoodfacts.SOURCE, "code": code, "payload": None} | values
                    )
                )
        except IntegrityError:
            db.execute(change)


def _suggest_parent(db: Connection, household_id: UUID, info: ProductInfo) -> ParentRef | None:
    """Only a clear match, because a wrong suggestion is easily accepted."""
    categories = info.categories or []
    # The product's name first, then the most specific category.
    names = [name.casefold() for name in (info.name, *reversed(categories)) if name]
    by_key = {
        row.name_key: ParentRef(id=row.id, name=row.name)
        for row in db.execute(
            select(parents).where(
                in_household(parents, household_id), parents.c.name_key.in_(names)
            )
        )
    }
    for name in names:
        if name in by_key:
            return by_key[name]

    # The last category alone says too little: spaghetti and penne can both end with
    # "Dry durum wheat pasta". Short lists end with something as wide as "Beverages".
    if len(categories) < 3:
        return None
    alike = {
        product.parent.id: product.parent
        for product in get_products(db, household_id, all_product_ids(db, household_id))
        if (product.info.categories or [])[-2:] == categories[-2:]
    }
    return next(iter(alike.values())) if len(alike) == 1 else None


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
        path = openfoodfacts.client.fetch_picture(code, record.payload, settings.pictures_dir)
        if path:
            return path
    raise TinkeeperError(ErrorCode.NOT_FOUND, "There is no picture")

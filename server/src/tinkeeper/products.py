"""Child products: barcodes, local edits, and information merged from all sources."""

from collections import defaultdict
from collections.abc import Collection, Mapping, Sequence
from pathlib import Path
from typing import Any
from uuid import UUID

from sqlalchemy import Connection, select

from tinkeeper import openfoodfacts
from tinkeeper.config import Settings
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.models import (
    Barcode,
    BarcodeLookup,
    Lot,
    ParentRef,
    Product,
    ProductCreate,
    ProductField,
    ProductInfo,
    ProductUpdate,
)
from tinkeeper.schema import barcodes, lots, parents, product_edits, products, source_records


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


def get_products(db: Connection, product_ids: Collection[UUID]) -> list[Product]:
    """In the order given. Only reads what is stored here, never asks a source."""
    parent_of = {
        row.id: ParentRef(id=row.parent_id, name=row.parent_name)
        for row in db.execute(
            select(products.c.id, products.c.parent_id, parents.c.name.label("parent_name"))
            .join_from(products, parents)
            .where(products.c.id.in_(product_ids))
        )
    }
    barcodes_of: defaultdict[UUID, list[Barcode]] = defaultdict(list)
    for row in db.execute(
        select(barcodes)
        .where(barcodes.c.product_id.in_(product_ids))
        .order_by(barcodes.c.product_id, barcodes.c.position)
    ):
        barcodes_of[row.product_id].append(
            Barcode(code=row.code, items_per_scan=row.items_per_scan)
        )
    lots_of: defaultdict[UUID, list[Lot]] = defaultdict(list)
    for row in db.execute(
        select(lots)
        .where(lots.c.product_id.in_(product_ids), lots.c.count > 0)
        .order_by(lots.c.expires_on.is_(None), lots.c.expires_on, lots.c.id)
    ):
        lots_of[row.product_id].append(Lot.model_validate(row, from_attributes=True))
    edits_of: defaultdict[UUID, dict[str, Any]] = defaultdict(dict)
    for row in db.execute(select(product_edits).where(product_edits.c.product_id.in_(product_ids))):
        edits_of[row.product_id][row.field] = row.value
    source_of = stored_info(db, [codes[0].code for codes in barcodes_of.values()])

    result: list[Product] = []
    for product_id in product_ids:
        parent = parent_of.get(product_id)
        if parent is None:
            raise TinkeeperError(ErrorCode.NOT_FOUND, "This product does not exist")
        codes = barcodes_of[product_id]
        source = source_of.get(codes[0].code) if codes else None
        edits = edits_of[product_id]
        info = merge(edits, [source] if source else [])
        result.append(
            Product(
                id=product_id,
                parent=parent,
                info=info,
                display_name=info.name or parent.name,
                edited_fields=[field for field in ProductField if field in edits],
                barcodes=codes,
                count=sum(lot.count for lot in lots_of[product_id]),
                lots=lots_of[product_id],
            )
        )
    return result


def create_product(db: Connection, request: ProductCreate) -> Product:
    raise NotImplementedError


def update_product(db: Connection, product_id: UUID, request: ProductUpdate) -> Product:
    raise NotImplementedError


def add_barcode(db: Connection, product_id: UUID, barcode: Barcode) -> Product:
    """Adding a barcode the product already has updates ``items_per_scan``."""
    raise NotImplementedError


def look_up(db: Connection, settings: Settings, code: str) -> BarcodeLookup:
    """May ask Open Food Facts. Must not hold a transaction while waiting for it."""
    raise NotImplementedError


def picture_file(db: Connection, settings: Settings, code: str) -> Path:
    """Fetched when first asked for, then kept."""
    raise NotImplementedError

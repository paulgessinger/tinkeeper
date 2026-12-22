"""Child products: barcodes, local edits, and information merged from all sources."""

import sqlite3
from collections.abc import Collection
from pathlib import Path
from uuid import UUID

from tinkeeper.config import Settings
from tinkeeper.models import (
    Barcode,
    BarcodeLookup,
    Product,
    ProductCreate,
    ProductInfo,
    ProductUpdate,
)


def merged_info(db: sqlite3.Connection, product_ids: Collection[UUID]) -> dict[UUID, ProductInfo]:
    """Only reads what is stored here, never asks a source. Used for every list of stock."""
    raise NotImplementedError


def stored_info(db: sqlite3.Connection, code: str) -> ProductInfo | None:
    """What the stored source records say about a barcode, without asking a source."""
    raise NotImplementedError


def get_products(db: sqlite3.Connection, product_ids: Collection[UUID]) -> list[Product]:
    """In the order given."""
    raise NotImplementedError


def create_product(db: sqlite3.Connection, request: ProductCreate) -> Product:
    raise NotImplementedError


def update_product(db: sqlite3.Connection, product_id: UUID, request: ProductUpdate) -> Product:
    raise NotImplementedError


def add_barcode(db: sqlite3.Connection, product_id: UUID, barcode: Barcode) -> Product:
    """Adding a barcode the product already has updates ``items_per_scan``."""
    raise NotImplementedError


def look_up(db: sqlite3.Connection, settings: Settings, code: str) -> BarcodeLookup:
    """May ask Open Food Facts. Must not hold a transaction while waiting for it."""
    raise NotImplementedError


def picture_file(db: sqlite3.Connection, settings: Settings, code: str) -> Path:
    """Fetched when first asked for, then kept."""
    raise NotImplementedError

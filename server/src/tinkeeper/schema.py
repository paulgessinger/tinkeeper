"""The household database. After a change, run ``just migration "<what changed>"``.

Written to work on PostgreSQL as well, although only SQLite is used and tested. The
``*_key`` columns hold the casefolded name, to compare names the same way everywhere.
"""

from datetime import UTC, datetime
from typing import Any, override

from sqlalchemy import (
    JSON,
    Boolean,
    CheckConstraint,
    Column,
    Date,
    DateTime,
    Dialect,
    Float,
    ForeignKey,
    Index,
    Integer,
    MetaData,
    String,
    Table,
    TypeDecorator,
    UniqueConstraint,
    Uuid,
)


class UtcDateTime(TypeDecorator[datetime]):
    """A time with a time zone. SQLite cannot store one, so it is always UTC."""

    impl = DateTime(timezone=True)
    cache_ok = True

    @override
    def process_bind_param(self, value: datetime | None, dialect: Dialect) -> datetime | None:
        if value is None:
            return None
        if value.tzinfo is None:
            raise ValueError("Times need a time zone")
        return value.astimezone(UTC)

    @override
    def process_result_value(self, value: Any | None, dialect: Dialect) -> datetime | None:
        if value is None:
            return None
        return value.replace(tzinfo=UTC) if value.tzinfo is None else value.astimezone(UTC)


metadata = MetaData(
    naming_convention={
        "ix": "ix_%(table_name)s_%(column_0_N_name)s",
        "uq": "uq_%(table_name)s_%(column_0_N_name)s",
        "ck": "ck_%(table_name)s_%(constraint_name)s",
        "fk": "fk_%(table_name)s_%(column_0_N_name)s",
        "pk": "pk_%(table_name)s",
    }
)

users = Table(
    "users",
    metadata,
    Column("id", Uuid, primary_key=True),
    Column("name", String, nullable=False),
    Column("is_admin", Boolean, nullable=False),
    Column("created_at", UtcDateTime, nullable=False),
)

identities = Table(
    "identities",
    metadata,
    Column("issuer", String, primary_key=True),
    Column("subject", String, primary_key=True),
    Column("user_id", Uuid, ForeignKey("users.id"), nullable=False),
)

sessions = Table(
    "sessions",
    metadata,
    Column("token_hash", String, primary_key=True),
    Column("user_id", Uuid, ForeignKey("users.id"), nullable=False),
    Column("kind", String, CheckConstraint("kind IN ('web', 'app')", name="kind"), nullable=False),
    Column("created_at", UtcDateTime, nullable=False),
    Column("expires_at", UtcDateTime, nullable=False),
)

login_codes = Table(
    "login_codes",
    metadata,
    Column("code_hash", String, primary_key=True),
    Column("user_id", Uuid, ForeignKey("users.id"), nullable=False),
    Column("code_challenge", String, nullable=False),
    Column("expires_at", UtcDateTime, nullable=False),
)

locations = Table(
    "locations",
    metadata,
    Column("id", Uuid, primary_key=True),
    Column("name", String, nullable=False),
    Column("name_key", String, nullable=False, unique=True),
)

parents = Table(
    "parents",
    metadata,
    Column("id", Uuid, primary_key=True),
    Column("name", String, nullable=False),
    Column("name_key", String, nullable=False, unique=True),
    Column("default_location_id", Uuid, ForeignKey("locations.id"), nullable=False),
    Column("asks_for_expiry", Boolean, nullable=False),
    Column("minimum_value", Float),
    Column("minimum_unit", String),
    CheckConstraint("minimum_value > 0", name="minimum_value"),
    CheckConstraint("minimum_unit IN ('items', 'g', 'ml')", name="minimum_unit"),
    CheckConstraint("(minimum_value IS NULL) = (minimum_unit IS NULL)", name="minimum"),
)

products = Table(
    "products",
    metadata,
    Column("id", Uuid, primary_key=True),
    Column("parent_id", Uuid, ForeignKey("parents.id"), nullable=False, index=True),
    Column("created_at", UtcDateTime, nullable=False),
)

# The first barcode of a product is the one with the lowest position.
barcodes = Table(
    "barcodes",
    metadata,
    Column("code", String, primary_key=True),
    Column("product_id", Uuid, ForeignKey("products.id"), nullable=False),
    Column("position", Integer, nullable=False),
    Column("items_per_scan", Integer, nullable=False),
    CheckConstraint("items_per_scan > 0", name="items_per_scan"),
    UniqueConstraint("product_id", "position"),
)

# No row: no local edit. A row with None, stored as a JSON null: deliberately empty.
product_edits = Table(
    "product_edits",
    metadata,
    Column("product_id", Uuid, ForeignKey("products.id"), primary_key=True),
    Column("field", String, primary_key=True),
    Column("value", JSON, nullable=False),
)

# What a source said about a barcode, with its original values. No payload: not found.
# Records of products in use stay here even when the Open Food Facts copy is rebuilt.
source_records = Table(
    "source_records",
    metadata,
    Column("source", String, primary_key=True),
    Column("code", String, primary_key=True),
    Column("payload", JSON(none_as_null=True)),
    Column("fetched_at", UtcDateTime, nullable=False),
)

# Unique by product, location and date. A unique constraint does not cover lots without
# a date, because no NULL equals another, so those have an index of their own.
lots = Table(
    "lots",
    metadata,
    Column("id", Uuid, primary_key=True),
    Column("product_id", Uuid, ForeignKey("products.id"), nullable=False),
    Column("location_id", Uuid, ForeignKey("locations.id"), nullable=False),
    Column("expires_on", Date),
    Column("count", Integer, nullable=False),
    CheckConstraint("count >= 0", name="count"),
    UniqueConstraint("product_id", "location_id", "expires_on"),
)
Index(
    "ix_lots_without_date",
    lots.c.product_id,
    lots.c.location_id,
    unique=True,
    sqlite_where=lots.c.expires_on.is_(None),
    postgresql_where=lots.c.expires_on.is_(None),
)

# `request` is the request as received, to tell a resent event from a reused id.
events = Table(
    "events",
    metadata,
    Column("seq", Integer, primary_key=True),
    Column("id", Uuid, nullable=False, unique=True),
    Column("type", String, nullable=False),
    Column("product_id", Uuid, ForeignKey("products.id"), nullable=False),
    Column("user_id", Uuid, ForeignKey("users.id"), nullable=False),
    Column("undoes", Uuid, ForeignKey("events.id"), unique=True),
    Column("request", JSON, nullable=False),
    Column("created_at", UtcDateTime, nullable=False),
    CheckConstraint("type IN ('add', 'use', 'discard', 'move', 'correct', 'undo')", name="type"),
    CheckConstraint("(type = 'undo') = (undoes IS NOT NULL)", name="undo"),
    Index("ix_events_product_id_seq", "product_id", "seq"),
)

# A lot's count is always the sum of its changes. A move has two of them.
event_changes = Table(
    "event_changes",
    metadata,
    Column("event_id", Uuid, ForeignKey("events.id"), primary_key=True),
    Column("lot_id", Uuid, ForeignKey("lots.id"), primary_key=True, index=True),
    Column("delta", Integer, nullable=False),
    CheckConstraint("delta <> 0", name="delta"),
)

# An item is waiting while both event_id and discarded_at are empty.
inbox = Table(
    "inbox",
    metadata,
    Column("id", Uuid, primary_key=True),
    Column("code", String, nullable=False),
    Column("scans", Integer, nullable=False),
    Column("location_id", Uuid, ForeignKey("locations.id")),
    Column("expires_on", Date),
    Column("user_id", Uuid, ForeignKey("users.id"), nullable=False),
    Column("created_at", UtcDateTime, nullable=False),
    Column("event_id", Uuid, ForeignKey("events.id"), unique=True),
    Column("discarded_at", UtcDateTime),
    CheckConstraint("scans > 0", name="scans"),
)

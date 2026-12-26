"""The household database. After a change, run ``just migration "<what changed>"``.

Written to work on PostgreSQL as well, although only SQLite is used and tested. The
``*_key`` columns hold the casefolded name, to compare names the same way everywhere.

What belongs to a household has its ``household_id`` in every key, also in those that refer
to it. The database itself then refuses a link between two households, and an id or a name
used in one of them is free in all others. Every query has to name the household, see
``in_household``. The tests check that.

Deleted products and parent products stay, because lots and events refer to them.
``in_household`` leaves them out, and the tests check that every query does, too.
"""

from datetime import UTC, date, datetime
from typing import Any, Final, override
from uuid import UUID, uuid5

from sqlalchemy import (
    JSON,
    BigInteger,
    Boolean,
    CheckConstraint,
    Column,
    ColumnElement,
    Date,
    DateTime,
    Dialect,
    Float,
    ForeignKey,
    ForeignKeyConstraint,
    FromClause,
    Index,
    Integer,
    LargeBinary,
    MetaData,
    PrimaryKeyConstraint,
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

households = Table(
    "households",
    metadata,
    Column("id", Uuid, primary_key=True),
    Column("name", String, nullable=False),
    Column("created_at", UtcDateTime, nullable=False),
    # Goes up with every change of its stock and products, see `rules.py`
    Column("change", BigInteger, nullable=False, default=0),
)


ALL_HOUSEHOLDS: Final = {"all_households": True}
"""Execution options for the few statements that are not about one household on purpose,
such as finding out whose session this is."""


WITH_DELETED: Final = {"with_deleted": True}
"""Execution options for the few statements that also find deleted products and parent
products on purpose, such as those for the history. See ``ever_in_household``."""


def in_household(table: FromClause, household_id: UUID) -> ColumnElement[bool]:
    """Without what was deleted. A join needs this for each table that has ``deleted_at``."""
    here = ever_in_household(table, household_id)
    return here & table.c.deleted_at.is_(None) if "deleted_at" in table.c else here


def ever_in_household(table: FromClause, household_id: UUID) -> ColumnElement[bool]:
    """Also what was deleted. The statement has to say so with ``WITH_DELETED``."""
    return table.c.household_id == household_id


def one(table: FromClause, household_id: UUID, row_id: UUID) -> ColumnElement[bool]:
    """The condition for one row. The id alone could be one of another household."""
    return in_household(table, household_id) & (table.c.id == row_id)


def _household() -> Column[UUID]:
    return Column("household_id", Uuid, nullable=False)


def _changed() -> Column[int]:
    """The number of the household when the row was last changed."""
    return Column("changed", BigInteger, nullable=False, default=0)


# What a phone can have as the last thing it knows. A phone with a number and id that are not here
# got them from a server whose database was replaced by a backup since, and starts again.
# Number 0 has none.
positions = Table(
    "positions",
    metadata,
    Column("household_id", Uuid, ForeignKey("households.id"), nullable=False),
    Column("change", BigInteger, nullable=False),
    Column("id", Uuid, nullable=False),
    PrimaryKeyConstraint("household_id", "change"),
)


def _refers_to(table: str, column: str, target: str = "id") -> ForeignKeyConstraint:
    """To something in the same household."""
    return ForeignKeyConstraint(
        ["household_id", column], [f"{table}.household_id", f"{table}.{target}"]
    )


# User ids are unique on the whole server, because sessions and passkeys refer to them.
# Someone who was removed stays here for the history, but has none of those.
users = Table(
    "users",
    metadata,
    Column("id", Uuid, primary_key=True),
    Column("household_id", Uuid, ForeignKey("households.id"), nullable=False),
    Column("name", String, nullable=False),
    # Of the household
    Column("is_admin", Boolean, nullable=False),
    # Only set by the setup link and on the command line, never by a request of someone else
    Column("is_server_admin", Boolean, nullable=False),
    Column("created_at", UtcDateTime, nullable=False),
    Column("removed_at", UtcDateTime),
    _changed(),
    UniqueConstraint("household_id", "id"),
    Index("ix_users_changed", "household_id", "changed"),
    CheckConstraint("removed_at IS NULL OR NOT is_server_admin", name="server_admin"),
)

passkeys = Table(
    "passkeys",
    metadata,
    Column("id", Uuid, primary_key=True),
    Column("credential_id", LargeBinary, nullable=False, unique=True),
    Column("user_id", Uuid, ForeignKey("users.id"), nullable=False),
    Column("public_key", LargeBinary, nullable=False),
    Column("sign_count", BigInteger, nullable=False),
    Column("name", String, nullable=False),
    Column("created_at", UtcDateTime, nullable=False),
    Column("last_used_at", UtcDateTime),
)

# Links that work once. They are deleted when they are used.
invites = Table(
    "invites",
    metadata,
    Column("id", Uuid, primary_key=True),
    Column("token_hash", String, nullable=False, unique=True),
    Column("kind", String, nullable=False),
    Column("household_id", Uuid, ForeignKey("households.id")),
    Column("user_id", Uuid),
    # Empty if it was made on the command line.
    Column("created_by", Uuid, ForeignKey("users.id")),
    Column("created_at", UtcDateTime, nullable=False),
    Column("expires_at", UtcDateTime, nullable=False),
    _refers_to("users", "user_id"),
    CheckConstraint(
        "(kind IN ('setup', 'household') AND household_id IS NULL AND user_id IS NULL)"
        " OR (kind = 'join' AND household_id IS NOT NULL AND user_id IS NULL)"
        " OR (kind = 'recovery' AND household_id IS NOT NULL AND user_id IS NOT NULL)",
        name="kind",
    ),
)

# Those made by the development login, which finds them by name.
dev_users = Table(
    "dev_users",
    metadata,
    _household(),
    Column("name_key", String, nullable=False),
    Column("user_id", Uuid, nullable=False),
    PrimaryKeyConstraint("household_id", "name_key"),
    _refers_to("users", "user_id"),
)

sessions = Table(
    "sessions",
    metadata,
    Column("token_hash", String, primary_key=True),
    # To refer to a session without its hash
    Column("id", Uuid, nullable=False, unique=True),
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
    Column("household_id", Uuid, ForeignKey("households.id"), nullable=False),
    Column("id", Uuid, nullable=False),
    Column("name", String, nullable=False),
    Column("name_key", String, nullable=False),
    _changed(),
    PrimaryKeyConstraint("household_id", "id"),
    UniqueConstraint("household_id", "name_key"),
    Index("ix_locations_changed", "household_id", "changed"),
)

parents = Table(
    "parents",
    metadata,
    _household(),
    Column("id", Uuid, nullable=False),
    Column("name", String, nullable=False),
    Column("name_key", String, nullable=False),
    # Empty once it is deleted, or that location could never be deleted
    Column("default_location_id", Uuid),
    Column("asks_for_expiry", Boolean, nullable=False),
    Column("asks_for_weight", Boolean, nullable=False, default=False),
    Column("asks_for_amount", Boolean, nullable=False, default=False),
    Column("minimum_value", Float),
    Column("minimum_unit", String),
    Column("deleted_at", UtcDateTime),
    _changed(),
    PrimaryKeyConstraint("household_id", "id"),
    Index("ix_parents_changed", "household_id", "changed"),
    _refers_to("locations", "default_location_id"),
    CheckConstraint("minimum_value > 0", name="minimum_value"),
    CheckConstraint("minimum_unit IN ('items', 'g', 'ml', 'pieces')", name="minimum_unit"),
    CheckConstraint("(minimum_value IS NULL) = (minimum_unit IS NULL)", name="minimum"),
    CheckConstraint(
        "default_location_id IS NOT NULL OR deleted_at IS NOT NULL", name="default_location"
    ),
)
# The name of a deleted one can be used again.
Index(
    "ix_parents_name",
    parents.c.household_id,
    parents.c.name_key,
    unique=True,
    sqlite_where=parents.c.deleted_at.is_(None),
    postgresql_where=parents.c.deleted_at.is_(None),
)

products = Table(
    "products",
    metadata,
    _household(),
    Column("id", Uuid, nullable=False),
    Column("parent_id", Uuid, nullable=False),
    Column("created_at", UtcDateTime, nullable=False),
    # Always set if its parent product is deleted
    Column("deleted_at", UtcDateTime),
    # Also when its barcodes or edits change, or what Open Food Facts says about one of them
    _changed(),
    PrimaryKeyConstraint("household_id", "id"),
    Index("ix_products_changed", "household_id", "changed"),
    _refers_to("parents", "parent_id"),
    Index("ix_products_parent", "household_id", "parent_id"),
)

# The first barcode of a product is the one with the lowest position.
barcodes = Table(
    "barcodes",
    metadata,
    _household(),
    Column("code", String, nullable=False),
    Column("product_id", Uuid, nullable=False),
    Column("position", Integer, nullable=False),
    Column("items_per_scan", Integer, nullable=False),
    PrimaryKeyConstraint("household_id", "code"),
    UniqueConstraint("household_id", "product_id", "position"),
    _refers_to("products", "product_id"),
    CheckConstraint("items_per_scan > 0", name="items_per_scan"),
)

# No row: no local edit. A row with None, stored as a JSON null: deliberately empty.
product_edits = Table(
    "product_edits",
    metadata,
    _household(),
    Column("product_id", Uuid, nullable=False),
    Column("field", String, nullable=False),
    Column("value", JSON, nullable=False),
    PrimaryKeyConstraint("household_id", "product_id", "field"),
    _refers_to("products", "product_id"),
)

# What a source said about a barcode, with its original values. No payload: not found.
# Records of products in use stay here even when the Open Food Facts copy is rebuilt.
# They are about barcodes, not about what anybody has, and all households share them.
source_records = Table(
    "source_records",
    metadata,
    Column("source", String, primary_key=True),
    Column("code", String, primary_key=True),
    Column("payload", JSON(none_as_null=True)),
    Column("fetched_at", UtcDateTime, nullable=False),
)

# Unique by product, location, date, weight and what is left in an item. A unique constraint does
# not cover lots without a date, because no NULL equals another, so those have an index of their
# own.
lots = Table(
    "lots",
    metadata,
    _household(),
    Column("id", Uuid, nullable=False),
    Column("product_id", Uuid, nullable=False),
    Column("location_id", Uuid, nullable=False),
    Column("expires_on", Date),
    # Of one item, in grams. 0 if it was not weighed: a NULL would need two more indexes.
    Column("weight", Integer, nullable=False, default=0),
    # What is still in one item. 0 and an empty text if nothing was taken out of it, for the same
    # reason.
    Column("left_value", Integer, nullable=False, default=0),
    Column("left_unit", String, nullable=False, default=""),
    Column("count", Integer, nullable=False),
    _changed(),
    PrimaryKeyConstraint("household_id", "id"),
    Index("ix_lots_changed", "household_id", "changed"),
    UniqueConstraint(
        "household_id",
        "product_id",
        "location_id",
        "expires_on",
        "weight",
        "left_value",
        "left_unit",
        name="uq_lots_same",  # The usual one would be too long for PostgreSQL.
    ),
    _refers_to("products", "product_id"),
    _refers_to("locations", "location_id"),
    CheckConstraint("weight >= 0", name="weight"),
    CheckConstraint("left_value >= 0", name="left_value"),
    CheckConstraint("left_unit IN ('', 'g', 'ml', 'pieces')", name="left_unit"),
    CheckConstraint("(left_value = 0) = (left_unit = '')", name="left"),
    CheckConstraint("count >= 0", name="count"),
)
Index(
    "ix_lots_without_date",
    lots.c.household_id,
    lots.c.product_id,
    lots.c.location_id,
    lots.c.weight,
    lots.c.left_value,
    lots.c.left_unit,
    unique=True,
    sqlite_where=lots.c.expires_on.is_(None),
    postgresql_where=lots.c.expires_on.is_(None),
)

_LOTS = UUID("5d0a3c1e-7c0b-4f0e-9a53-2b8f1f6f4c77")


def id_of_lot(
    product_id: UUID, location_id: UUID, expires_on: date | None, weight: int | None
) -> UUID:
    """Everybody gets the same id for the same lot, also a phone without a connection.

    Only for lots that nothing was taken out of, as in the demo. Never change this:
    `rules/src/rows.rs` does the same.
    """
    return uuid5(_LOTS, f"{product_id}/{location_id}/{expires_on or ''}/{weight or 0}")


# Those that came with an id, to answer the same when one is sent again. `content` is in the
# format of `api/commands.md`. Refusals are only stored for phones that sync.
commands = Table(
    "commands",
    metadata,
    _household(),
    Column("id", Uuid, nullable=False),
    Column("user_id", Uuid, nullable=False),
    Column("content", JSON, nullable=False),
    # Both empty if it was done
    Column("refusal_code", String),
    Column("refusal_message", String),
    # When somebody made it, and when it arrived
    Column("made_at", UtcDateTime, nullable=False),
    Column("created_at", UtcDateTime, nullable=False),
    PrimaryKeyConstraint("household_id", "id"),
    _refers_to("users", "user_id"),
    CheckConstraint("(refusal_code IS NULL) = (refusal_message IS NULL)", name="refusal"),
)

# What was removed, and what it became: the parent product it was merged into. Nothing for a
# location. Deleted products and parent products are not here, they have `deleted_at`.
gone = Table(
    "gone",
    metadata,
    _household(),
    Column("thing", String, nullable=False),
    Column("id", Uuid, nullable=False),
    Column("became", Uuid),
    _changed(),
    PrimaryKeyConstraint("household_id", "thing", "id"),
    Index("ix_gone_changed", "household_id", "changed"),
    CheckConstraint("thing IN ('location', 'parent', 'product')", name="thing"),
)

# The id is that of its command. The history is in the order of `made_at`, `changed` and `id`.
events = Table(
    "events",
    metadata,
    Column("seq", Integer, primary_key=True),
    _household(),
    Column("id", Uuid, nullable=False),
    Column("type", String, nullable=False),
    Column("product_id", Uuid, nullable=False),
    Column("user_id", Uuid, nullable=False),
    # The app session that sent it, which can be over by now. Nothing for the web
    Column("device_id", Uuid),
    Column("undoes", Uuid),
    # What was taken out of one item, or put back into it by undoing that
    Column("amount_value", Integer),
    Column("amount_unit", String),
    # How many items were gone already when it arrived. If all were, it has no changes.
    Column("short", Integer, nullable=False, default=0),
    # What one item cost. Here and not in the lot, where purchases at several prices can end up.
    Column("price", Float),
    Column("currency", String),
    Column("receipt_line_id", Uuid),
    # When somebody made it, and when it was stored
    Column("made_at", UtcDateTime, nullable=False),
    Column("created_at", UtcDateTime, nullable=False),
    _changed(),
    UniqueConstraint("household_id", "id"),
    UniqueConstraint("household_id", "undoes"),
    _refers_to("products", "product_id"),
    _refers_to("users", "user_id"),
    _refers_to("events", "undoes"),
    CheckConstraint(
        "type IN ('add', 'use', 'discard', 'move', 'set_expiry', 'set_weight', 'set_left',"
        " 'correct', 'undo')",
        name="type",
    ),
    CheckConstraint("(type = 'undo') = (undoes IS NOT NULL)", name="undo"),
    CheckConstraint("amount_value > 0", name="amount_value"),
    CheckConstraint("amount_unit IN ('g', 'ml', 'pieces')", name="amount_unit"),
    CheckConstraint("(amount_value IS NULL) = (amount_unit IS NULL)", name="amount"),
    CheckConstraint("short >= 0", name="short"),
    CheckConstraint("price >= 0", name="price_value"),
    CheckConstraint("(price IS NULL) = (currency IS NULL)", name="price"),
    Index("ix_events_household", "household_id", "made_at", "changed", "id"),
    Index("ix_events_product", "household_id", "product_id", "made_at", "changed", "id"),
    Index("ix_events_changed", "household_id", "changed"),
)

# A lot's count is always the sum of its changes. A move, a new date, a new weight and taking a
# part out of an item have two of them.
event_changes = Table(
    "event_changes",
    metadata,
    _household(),
    Column("event_id", Uuid, nullable=False),
    Column("lot_id", Uuid, nullable=False),
    Column("delta", Integer, nullable=False),
    PrimaryKeyConstraint("household_id", "event_id", "lot_id"),
    _refers_to("events", "event_id"),
    _refers_to("lots", "lot_id"),
    Index("ix_event_changes_lot", "household_id", "lot_id"),
    CheckConstraint("delta <> 0", name="delta"),
)

# An item is waiting while both event_id and discarded_at are empty.
inbox = Table(
    "inbox",
    metadata,
    _household(),
    Column("id", Uuid, nullable=False),
    Column("code", String, nullable=False),
    Column("scans", Integer, nullable=False),
    Column("location_id", Uuid),
    Column("expires_on", Date),
    Column("user_id", Uuid, nullable=False),
    Column("created_at", UtcDateTime, nullable=False),
    Column("event_id", Uuid),
    Column("discarded_at", UtcDateTime),
    # Also when Open Food Facts says something else about the code
    _changed(),
    PrimaryKeyConstraint("household_id", "id"),
    UniqueConstraint("household_id", "event_id"),
    Index("ix_inbox_changed", "household_id", "changed"),
    _refers_to("locations", "location_id"),
    _refers_to("users", "user_id"),
    _refers_to("events", "event_id"),
    CheckConstraint("scans > 0", name="scans"),
)

# What the phone read from a receipt, never the photo. See "Receipts" in docs/design.md.
# `same_key` is chain, date, time and number together, and only set if all four are known:
# the same receipt again opens the one already read.
receipts = Table(
    "receipts",
    metadata,
    _household(),
    Column("id", Uuid, nullable=False),
    Column("chain", String),
    Column("date", Date),
    Column("time", String),
    Column("number", String),
    Column("same_key", String),
    Column("currency", String, nullable=False),
    # In cents, as printed.
    Column("total", Integer),
    Column("user_id", Uuid, nullable=False),
    Column("created_at", UtcDateTime, nullable=False),
    PrimaryKeyConstraint("household_id", "id"),
    UniqueConstraint("household_id", "same_key"),
    _refers_to("users", "user_id"),
    Index("ix_receipts_created", "household_id", "created_at"),
)

# A line is open until it is put in (`event_id`, the "add", which also refers back to the
# line) or is not food. Undoing the add empties `event_id` again. "Later" changes nothing.
receipt_lines = Table(
    "receipt_lines",
    metadata,
    _household(),
    Column("id", Uuid, nullable=False),
    Column("receipt_id", Uuid, nullable=False),
    Column("position", Integer, nullable=False),
    Column("kind", String, nullable=False),
    Column("text", String, nullable=False),
    # In cents, after discounts and without deposit. Returned bottles are negative.
    Column("amount", Integer, nullable=False),
    Column("count", Integer, nullable=False),
    Column("count_from_deposit", Boolean, nullable=False),
    Column("unit_price", Integer),
    Column("grams", Integer),
    Column("deposit", Integer, nullable=False),
    Column("discount", Integer, nullable=False),
    Column("not_food", Boolean, nullable=False),
    Column("event_id", Uuid),
    PrimaryKeyConstraint("household_id", "id"),
    UniqueConstraint("household_id", "receipt_id", "position"),
    UniqueConstraint("household_id", "event_id"),
    _refers_to("receipts", "receipt_id"),
    _refers_to("events", "event_id"),
    CheckConstraint("kind IN ('item', 'deposit', 'bag')", name="kind"),
    CheckConstraint("count > 0", name="count"),
    CheckConstraint("grams > 0", name="grams"),
    CheckConstraint("NOT (not_food AND event_id IS NOT NULL)", name="settled_once"),
)

# A line put in before, by `receipts.link_key` of chain and line, leads to that product. Made
# or replaced whenever a line is put in. One to a deleted product is ignored.
receipt_links = Table(
    "receipt_links",
    metadata,
    _household(),
    Column("key", String, nullable=False),
    Column("product_id", Uuid, nullable=False),
    Column("updated_at", UtcDateTime, nullable=False),
    PrimaryKeyConstraint("household_id", "key"),
    _refers_to("products", "product_id"),
)

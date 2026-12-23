"""initial

The revision is not just 0001, so that a database from before there were households is refused.
"""

import sqlalchemy as sa
from alembic import op

from tinkeeper import schema

revision = "households_0001"
down_revision = None


def upgrade() -> None:
    op.create_table(
        "households",
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.Column("name", sa.String(), nullable=False),
        sa.Column("created_at", schema.UtcDateTime(timezone=True), nullable=False),
        sa.PrimaryKeyConstraint("id", name=op.f("pk_households")),
    )
    op.create_table(
        "source_records",
        sa.Column("source", sa.String(), nullable=False),
        sa.Column("code", sa.String(), nullable=False),
        sa.Column("payload", sa.JSON(none_as_null=True), nullable=True),
        sa.Column("fetched_at", schema.UtcDateTime(timezone=True), nullable=False),
        sa.PrimaryKeyConstraint("source", "code", name=op.f("pk_source_records")),
    )
    op.create_table(
        "locations",
        sa.Column("household_id", sa.Uuid(), nullable=False),
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.Column("name", sa.String(), nullable=False),
        sa.Column("name_key", sa.String(), nullable=False),
        sa.ForeignKeyConstraint(
            ["household_id"], ["households.id"], name=op.f("fk_locations_household_id")
        ),
        sa.PrimaryKeyConstraint("household_id", "id", name=op.f("pk_locations")),
        sa.UniqueConstraint(
            "household_id", "name_key", name=op.f("uq_locations_household_id_name_key")
        ),
    )
    op.create_table(
        "users",
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.Column("household_id", sa.Uuid(), nullable=False),
        sa.Column("name", sa.String(), nullable=False),
        sa.Column("is_admin", sa.Boolean(), nullable=False),
        sa.Column("is_server_admin", sa.Boolean(), nullable=False),
        sa.Column("created_at", schema.UtcDateTime(timezone=True), nullable=False),
        sa.Column("removed_at", schema.UtcDateTime(timezone=True), nullable=True),
        sa.CheckConstraint(
            "removed_at IS NULL OR NOT is_server_admin", name=op.f("ck_users_server_admin")
        ),
        sa.ForeignKeyConstraint(
            ["household_id"], ["households.id"], name=op.f("fk_users_household_id")
        ),
        sa.PrimaryKeyConstraint("id", name=op.f("pk_users")),
        sa.UniqueConstraint("household_id", "id", name=op.f("uq_users_household_id_id")),
    )
    op.create_table(
        "dev_users",
        sa.Column("household_id", sa.Uuid(), nullable=False),
        sa.Column("name_key", sa.String(), nullable=False),
        sa.Column("user_id", sa.Uuid(), nullable=False),
        sa.ForeignKeyConstraint(
            ["household_id", "user_id"],
            ["users.household_id", "users.id"],
            name=op.f("fk_dev_users_household_id_user_id"),
        ),
        sa.PrimaryKeyConstraint("household_id", "name_key", name=op.f("pk_dev_users")),
    )
    op.create_table(
        "invites",
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.Column("token_hash", sa.String(), nullable=False),
        sa.Column("kind", sa.String(), nullable=False),
        sa.Column("household_id", sa.Uuid(), nullable=True),
        sa.Column("user_id", sa.Uuid(), nullable=True),
        sa.Column("created_by", sa.Uuid(), nullable=True),
        sa.Column("created_at", schema.UtcDateTime(timezone=True), nullable=False),
        sa.Column("expires_at", schema.UtcDateTime(timezone=True), nullable=False),
        sa.CheckConstraint(
            "(kind IN ('setup', 'household') AND household_id IS NULL AND user_id IS NULL) OR (kind = 'join' AND household_id IS NOT NULL AND user_id IS NULL) OR (kind = 'recovery' AND household_id IS NOT NULL AND user_id IS NOT NULL)",
            name=op.f("ck_invites_kind"),
        ),
        sa.ForeignKeyConstraint(["created_by"], ["users.id"], name=op.f("fk_invites_created_by")),
        sa.ForeignKeyConstraint(
            ["household_id", "user_id"],
            ["users.household_id", "users.id"],
            name=op.f("fk_invites_household_id_user_id"),
        ),
        sa.ForeignKeyConstraint(
            ["household_id"], ["households.id"], name=op.f("fk_invites_household_id")
        ),
        sa.PrimaryKeyConstraint("id", name=op.f("pk_invites")),
        sa.UniqueConstraint("token_hash", name=op.f("uq_invites_token_hash")),
    )
    op.create_table(
        "login_codes",
        sa.Column("code_hash", sa.String(), nullable=False),
        sa.Column("user_id", sa.Uuid(), nullable=False),
        sa.Column("code_challenge", sa.String(), nullable=False),
        sa.Column("expires_at", schema.UtcDateTime(timezone=True), nullable=False),
        sa.ForeignKeyConstraint(["user_id"], ["users.id"], name=op.f("fk_login_codes_user_id")),
        sa.PrimaryKeyConstraint("code_hash", name=op.f("pk_login_codes")),
    )
    op.create_table(
        "parents",
        sa.Column("household_id", sa.Uuid(), nullable=False),
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.Column("name", sa.String(), nullable=False),
        sa.Column("name_key", sa.String(), nullable=False),
        sa.Column("default_location_id", sa.Uuid(), nullable=False),
        sa.Column("asks_for_expiry", sa.Boolean(), nullable=False),
        sa.Column("minimum_value", sa.Float(), nullable=True),
        sa.Column("minimum_unit", sa.String(), nullable=True),
        sa.CheckConstraint(
            "minimum_unit IN ('items', 'g', 'ml')", name=op.f("ck_parents_minimum_unit")
        ),
        sa.CheckConstraint(
            "(minimum_value IS NULL) = (minimum_unit IS NULL)", name=op.f("ck_parents_minimum")
        ),
        sa.CheckConstraint("minimum_value > 0", name=op.f("ck_parents_minimum_value")),
        sa.ForeignKeyConstraint(
            ["household_id", "default_location_id"],
            ["locations.household_id", "locations.id"],
            name=op.f("fk_parents_household_id_default_location_id"),
        ),
        sa.PrimaryKeyConstraint("household_id", "id", name=op.f("pk_parents")),
        sa.UniqueConstraint(
            "household_id", "name_key", name=op.f("uq_parents_household_id_name_key")
        ),
    )
    op.create_table(
        "passkeys",
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.Column("credential_id", sa.LargeBinary(), nullable=False),
        sa.Column("user_id", sa.Uuid(), nullable=False),
        sa.Column("public_key", sa.LargeBinary(), nullable=False),
        sa.Column("sign_count", sa.BigInteger(), nullable=False),
        sa.Column("name", sa.String(), nullable=False),
        sa.Column("created_at", schema.UtcDateTime(timezone=True), nullable=False),
        sa.Column("last_used_at", schema.UtcDateTime(timezone=True), nullable=True),
        sa.ForeignKeyConstraint(["user_id"], ["users.id"], name=op.f("fk_passkeys_user_id")),
        sa.PrimaryKeyConstraint("id", name=op.f("pk_passkeys")),
        sa.UniqueConstraint("credential_id", name=op.f("uq_passkeys_credential_id")),
    )
    op.create_table(
        "sessions",
        sa.Column("token_hash", sa.String(), nullable=False),
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.Column("user_id", sa.Uuid(), nullable=False),
        sa.Column("kind", sa.String(), nullable=False),
        sa.Column("created_at", schema.UtcDateTime(timezone=True), nullable=False),
        sa.Column("expires_at", schema.UtcDateTime(timezone=True), nullable=False),
        sa.ForeignKeyConstraint(["user_id"], ["users.id"], name=op.f("fk_sessions_user_id")),
        sa.CheckConstraint("kind IN ('web', 'app')", name=op.f("ck_sessions_kind")),
        sa.PrimaryKeyConstraint("token_hash", name=op.f("pk_sessions")),
        sa.UniqueConstraint("id", name=op.f("uq_sessions_id")),
    )
    op.create_table(
        "products",
        sa.Column("household_id", sa.Uuid(), nullable=False),
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.Column("parent_id", sa.Uuid(), nullable=False),
        sa.Column("created_at", schema.UtcDateTime(timezone=True), nullable=False),
        sa.ForeignKeyConstraint(
            ["household_id", "parent_id"],
            ["parents.household_id", "parents.id"],
            name=op.f("fk_products_household_id_parent_id"),
        ),
        sa.PrimaryKeyConstraint("household_id", "id", name=op.f("pk_products")),
    )
    with op.batch_alter_table("products", schema=None) as batch_op:
        batch_op.create_index("ix_products_parent", ["household_id", "parent_id"], unique=False)

    op.create_table(
        "barcodes",
        sa.Column("household_id", sa.Uuid(), nullable=False),
        sa.Column("code", sa.String(), nullable=False),
        sa.Column("product_id", sa.Uuid(), nullable=False),
        sa.Column("position", sa.Integer(), nullable=False),
        sa.Column("items_per_scan", sa.Integer(), nullable=False),
        sa.CheckConstraint("items_per_scan > 0", name=op.f("ck_barcodes_items_per_scan")),
        sa.ForeignKeyConstraint(
            ["household_id", "product_id"],
            ["products.household_id", "products.id"],
            name=op.f("fk_barcodes_household_id_product_id"),
        ),
        sa.PrimaryKeyConstraint("household_id", "code", name=op.f("pk_barcodes")),
        sa.UniqueConstraint(
            "household_id",
            "product_id",
            "position",
            name=op.f("uq_barcodes_household_id_product_id_position"),
        ),
    )
    op.create_table(
        "events",
        sa.Column("seq", sa.Integer(), nullable=False),
        sa.Column("household_id", sa.Uuid(), nullable=False),
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.Column("type", sa.String(), nullable=False),
        sa.Column("product_id", sa.Uuid(), nullable=False),
        sa.Column("user_id", sa.Uuid(), nullable=False),
        sa.Column("undoes", sa.Uuid(), nullable=True),
        sa.Column("request", sa.JSON(), nullable=False),
        sa.Column("created_at", schema.UtcDateTime(timezone=True), nullable=False),
        sa.CheckConstraint("(type = 'undo') = (undoes IS NOT NULL)", name=op.f("ck_events_undo")),
        sa.CheckConstraint(
            "type IN ('add', 'use', 'discard', 'move', 'correct', 'undo')",
            name=op.f("ck_events_type"),
        ),
        sa.ForeignKeyConstraint(
            ["household_id", "product_id"],
            ["products.household_id", "products.id"],
            name=op.f("fk_events_household_id_product_id"),
        ),
        sa.ForeignKeyConstraint(
            ["household_id", "undoes"],
            ["events.household_id", "events.id"],
            name=op.f("fk_events_household_id_undoes"),
        ),
        sa.ForeignKeyConstraint(
            ["household_id", "user_id"],
            ["users.household_id", "users.id"],
            name=op.f("fk_events_household_id_user_id"),
        ),
        sa.PrimaryKeyConstraint("seq", name=op.f("pk_events")),
        sa.UniqueConstraint("household_id", "id", name=op.f("uq_events_household_id_id")),
        sa.UniqueConstraint("household_id", "undoes", name=op.f("uq_events_household_id_undoes")),
    )
    with op.batch_alter_table("events", schema=None) as batch_op:
        batch_op.create_index("ix_events_household", ["household_id", "seq"], unique=False)
        batch_op.create_index(
            "ix_events_product", ["household_id", "product_id", "seq"], unique=False
        )

    op.create_table(
        "lots",
        sa.Column("household_id", sa.Uuid(), nullable=False),
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.Column("product_id", sa.Uuid(), nullable=False),
        sa.Column("location_id", sa.Uuid(), nullable=False),
        sa.Column("expires_on", sa.Date(), nullable=True),
        sa.Column("count", sa.Integer(), nullable=False),
        sa.CheckConstraint("count >= 0", name=op.f("ck_lots_count")),
        sa.ForeignKeyConstraint(
            ["household_id", "location_id"],
            ["locations.household_id", "locations.id"],
            name=op.f("fk_lots_household_id_location_id"),
        ),
        sa.ForeignKeyConstraint(
            ["household_id", "product_id"],
            ["products.household_id", "products.id"],
            name=op.f("fk_lots_household_id_product_id"),
        ),
        sa.PrimaryKeyConstraint("household_id", "id", name=op.f("pk_lots")),
        sa.UniqueConstraint(
            "household_id",
            "product_id",
            "location_id",
            "expires_on",
            name=op.f("uq_lots_household_id_product_id_location_id_expires_on"),
        ),
    )
    with op.batch_alter_table("lots", schema=None) as batch_op:
        batch_op.create_index(
            "ix_lots_without_date",
            ["household_id", "product_id", "location_id"],
            unique=True,
            sqlite_where=sa.text("expires_on IS NULL"),
            postgresql_where=sa.text("expires_on IS NULL"),
        )

    op.create_table(
        "product_edits",
        sa.Column("household_id", sa.Uuid(), nullable=False),
        sa.Column("product_id", sa.Uuid(), nullable=False),
        sa.Column("field", sa.String(), nullable=False),
        sa.Column("value", sa.JSON(), nullable=False),
        sa.ForeignKeyConstraint(
            ["household_id", "product_id"],
            ["products.household_id", "products.id"],
            name=op.f("fk_product_edits_household_id_product_id"),
        ),
        sa.PrimaryKeyConstraint(
            "household_id", "product_id", "field", name=op.f("pk_product_edits")
        ),
    )
    op.create_table(
        "event_changes",
        sa.Column("household_id", sa.Uuid(), nullable=False),
        sa.Column("event_id", sa.Uuid(), nullable=False),
        sa.Column("lot_id", sa.Uuid(), nullable=False),
        sa.Column("delta", sa.Integer(), nullable=False),
        sa.CheckConstraint("delta <> 0", name=op.f("ck_event_changes_delta")),
        sa.ForeignKeyConstraint(
            ["household_id", "event_id"],
            ["events.household_id", "events.id"],
            name=op.f("fk_event_changes_household_id_event_id"),
        ),
        sa.ForeignKeyConstraint(
            ["household_id", "lot_id"],
            ["lots.household_id", "lots.id"],
            name=op.f("fk_event_changes_household_id_lot_id"),
        ),
        sa.PrimaryKeyConstraint(
            "household_id", "event_id", "lot_id", name=op.f("pk_event_changes")
        ),
    )
    with op.batch_alter_table("event_changes", schema=None) as batch_op:
        batch_op.create_index("ix_event_changes_lot", ["household_id", "lot_id"], unique=False)

    op.create_table(
        "inbox",
        sa.Column("household_id", sa.Uuid(), nullable=False),
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.Column("code", sa.String(), nullable=False),
        sa.Column("scans", sa.Integer(), nullable=False),
        sa.Column("location_id", sa.Uuid(), nullable=True),
        sa.Column("expires_on", sa.Date(), nullable=True),
        sa.Column("user_id", sa.Uuid(), nullable=False),
        sa.Column("created_at", schema.UtcDateTime(timezone=True), nullable=False),
        sa.Column("event_id", sa.Uuid(), nullable=True),
        sa.Column("discarded_at", schema.UtcDateTime(timezone=True), nullable=True),
        sa.CheckConstraint("scans > 0", name=op.f("ck_inbox_scans")),
        sa.ForeignKeyConstraint(
            ["household_id", "event_id"],
            ["events.household_id", "events.id"],
            name=op.f("fk_inbox_household_id_event_id"),
        ),
        sa.ForeignKeyConstraint(
            ["household_id", "location_id"],
            ["locations.household_id", "locations.id"],
            name=op.f("fk_inbox_household_id_location_id"),
        ),
        sa.ForeignKeyConstraint(
            ["household_id", "user_id"],
            ["users.household_id", "users.id"],
            name=op.f("fk_inbox_household_id_user_id"),
        ),
        sa.PrimaryKeyConstraint("household_id", "id", name=op.f("pk_inbox")),
        sa.UniqueConstraint(
            "household_id", "event_id", name=op.f("uq_inbox_household_id_event_id")
        ),
    )

"""what was read from receipts, and the lines remembered from them"""

import sqlalchemy as sa
from alembic import op

from tinkeeper import schema

revision = "households_0006"
down_revision = "households_0005"


def upgrade() -> None:
    op.create_table(
        "receipts",
        sa.Column("household_id", sa.Uuid(), nullable=False),
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.Column("chain", sa.String(), nullable=True),
        sa.Column("date", sa.Date(), nullable=True),
        sa.Column("time", sa.String(), nullable=True),
        sa.Column("number", sa.String(), nullable=True),
        sa.Column("same_key", sa.String(), nullable=True),
        sa.Column("currency", sa.String(), nullable=False),
        sa.Column("total", sa.Integer(), nullable=True),
        sa.Column("user_id", sa.Uuid(), nullable=False),
        sa.Column("created_at", schema.UtcDateTime(timezone=True), nullable=False),
        sa.ForeignKeyConstraint(
            ["household_id", "user_id"],
            ["users.household_id", "users.id"],
            name=op.f("fk_receipts_household_id_user_id"),
        ),
        sa.PrimaryKeyConstraint("household_id", "id", name=op.f("pk_receipts")),
        sa.UniqueConstraint(
            "household_id", "same_key", name=op.f("uq_receipts_household_id_same_key")
        ),
    )
    with op.batch_alter_table("receipts", schema=None) as batch_op:
        batch_op.create_index("ix_receipts_created", ["household_id", "created_at"], unique=False)

    op.create_table(
        "receipt_links",
        sa.Column("household_id", sa.Uuid(), nullable=False),
        sa.Column("key", sa.String(), nullable=False),
        sa.Column("product_id", sa.Uuid(), nullable=False),
        sa.Column("updated_at", schema.UtcDateTime(timezone=True), nullable=False),
        sa.ForeignKeyConstraint(
            ["household_id", "product_id"],
            ["products.household_id", "products.id"],
            name=op.f("fk_receipt_links_household_id_product_id"),
        ),
        sa.PrimaryKeyConstraint("household_id", "key", name=op.f("pk_receipt_links")),
    )
    op.create_table(
        "receipt_lines",
        sa.Column("household_id", sa.Uuid(), nullable=False),
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.Column("receipt_id", sa.Uuid(), nullable=False),
        sa.Column("position", sa.Integer(), nullable=False),
        sa.Column("kind", sa.String(), nullable=False),
        sa.Column("text", sa.String(), nullable=False),
        sa.Column("amount", sa.Integer(), nullable=False),
        sa.Column("count", sa.Integer(), nullable=False),
        sa.Column("count_from_deposit", sa.Boolean(), nullable=False),
        sa.Column("unit_price", sa.Integer(), nullable=True),
        sa.Column("grams", sa.Integer(), nullable=True),
        sa.Column("deposit", sa.Integer(), nullable=False),
        sa.Column("discount", sa.Integer(), nullable=False),
        sa.Column("not_food", sa.Boolean(), nullable=False),
        sa.Column("event_id", sa.Uuid(), nullable=True),
        sa.CheckConstraint(
            "kind IN ('item', 'deposit', 'bag')", name=op.f("ck_receipt_lines_kind")
        ),
        sa.CheckConstraint(
            "NOT (not_food AND event_id IS NOT NULL)", name=op.f("ck_receipt_lines_settled_once")
        ),
        sa.CheckConstraint("count > 0", name=op.f("ck_receipt_lines_count")),
        sa.CheckConstraint("grams > 0", name=op.f("ck_receipt_lines_grams")),
        sa.ForeignKeyConstraint(
            ["household_id", "event_id"],
            ["events.household_id", "events.id"],
            name=op.f("fk_receipt_lines_household_id_event_id"),
        ),
        sa.ForeignKeyConstraint(
            ["household_id", "receipt_id"],
            ["receipts.household_id", "receipts.id"],
            name=op.f("fk_receipt_lines_household_id_receipt_id"),
        ),
        sa.PrimaryKeyConstraint("household_id", "id", name=op.f("pk_receipt_lines")),
        sa.UniqueConstraint(
            "household_id", "event_id", name=op.f("uq_receipt_lines_household_id_event_id")
        ),
        sa.UniqueConstraint(
            "household_id",
            "receipt_id",
            "position",
            name=op.f("uq_receipt_lines_household_id_receipt_id_position"),
        ),
    )

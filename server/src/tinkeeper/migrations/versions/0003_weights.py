"""weights of single items, and pieces as a unit"""

import sqlalchemy as sa
from alembic import op

revision = "households_0003"
down_revision = "households_0002"


def upgrade() -> None:
    # The defaults are only for the rows that are there already.
    with op.batch_alter_table("parents") as batch_op:
        batch_op.add_column(
            sa.Column("asks_for_weight", sa.Boolean(), nullable=False, server_default=sa.false())
        )
        batch_op.drop_constraint(op.f("ck_parents_minimum_unit"), type_="check")
        batch_op.create_check_constraint(
            op.f("ck_parents_minimum_unit"), "minimum_unit IN ('items', 'g', 'ml', 'pieces')"
        )
    with op.batch_alter_table("parents") as batch_op:
        batch_op.alter_column("asks_for_weight", server_default=None)

    with op.batch_alter_table("lots") as batch_op:
        batch_op.add_column(sa.Column("weight", sa.Integer(), nullable=False, server_default="0"))
        batch_op.create_check_constraint(op.f("ck_lots_weight"), "weight >= 0")
        batch_op.drop_index("ix_lots_without_date")
        batch_op.drop_constraint(
            op.f("uq_lots_household_id_product_id_location_id_expires_on"), type_="unique"
        )
        batch_op.create_unique_constraint(
            op.f("uq_lots_household_id_product_id_location_id_expires_on_weight"),
            ["household_id", "product_id", "location_id", "expires_on", "weight"],
        )
    with op.batch_alter_table("lots") as batch_op:
        batch_op.alter_column("weight", server_default=None)
        batch_op.create_index(
            "ix_lots_without_date",
            ["household_id", "product_id", "location_id", "weight"],
            unique=True,
            sqlite_where=sa.text("expires_on IS NULL"),
            postgresql_where=sa.text("expires_on IS NULL"),
        )

    with op.batch_alter_table("events") as batch_op:
        batch_op.drop_constraint(op.f("ck_events_type"), type_="check")
        batch_op.create_check_constraint(
            op.f("ck_events_type"),
            "type IN ('add', 'use', 'discard', 'move', 'set_expiry', 'set_weight', 'correct',"
            " 'undo')",
        )

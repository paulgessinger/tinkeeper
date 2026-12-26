"""what is left in items, and parts that were taken out of them"""

import sqlalchemy as sa
from alembic import op

revision = "households_0009"
down_revision = "households_0008"


def upgrade() -> None:
    # The defaults are only for the rows that are there already.
    with op.batch_alter_table("parents") as batch_op:
        batch_op.add_column(
            sa.Column("asks_for_amount", sa.Boolean(), nullable=False, server_default=sa.false())
        )
    with op.batch_alter_table("parents") as batch_op:
        batch_op.alter_column("asks_for_amount", server_default=None)

    with op.batch_alter_table("lots") as batch_op:
        batch_op.add_column(
            sa.Column("left_value", sa.Integer(), nullable=False, server_default="0")
        )
        batch_op.add_column(sa.Column("left_unit", sa.String(), nullable=False, server_default=""))
        batch_op.drop_index("ix_lots_without_date")
        batch_op.drop_constraint(
            op.f("uq_lots_household_id_product_id_location_id_expires_on_weight"), type_="unique"
        )
        batch_op.create_unique_constraint(
            op.f("uq_lots_same"),
            [
                "household_id",
                "product_id",
                "location_id",
                "expires_on",
                "weight",
                "left_value",
                "left_unit",
            ],
        )
    with op.batch_alter_table("lots") as batch_op:
        batch_op.alter_column("left_value", server_default=None)
        batch_op.alter_column("left_unit", server_default=None)
        batch_op.create_check_constraint(op.f("ck_lots_left_value"), "left_value >= 0")
        batch_op.create_check_constraint(
            op.f("ck_lots_left_unit"), "left_unit IN ('', 'g', 'ml', 'pieces')"
        )
        batch_op.create_check_constraint(
            op.f("ck_lots_left"), "(left_value = 0) = (left_unit = '')"
        )
        batch_op.create_index(
            "ix_lots_without_date",
            ["household_id", "product_id", "location_id", "weight", "left_value", "left_unit"],
            unique=True,
            sqlite_where=sa.text("expires_on IS NULL"),
            postgresql_where=sa.text("expires_on IS NULL"),
        )

    with op.batch_alter_table("events") as batch_op:
        batch_op.add_column(sa.Column("amount_value", sa.Integer()))
        batch_op.add_column(sa.Column("amount_unit", sa.String()))
        batch_op.create_check_constraint(op.f("ck_events_amount_value"), "amount_value > 0")
        batch_op.create_check_constraint(
            op.f("ck_events_amount_unit"), "amount_unit IN ('g', 'ml', 'pieces')"
        )
        batch_op.create_check_constraint(
            op.f("ck_events_amount"), "(amount_value IS NULL) = (amount_unit IS NULL)"
        )
        batch_op.drop_constraint(op.f("ck_events_type"), type_="check")
        batch_op.create_check_constraint(
            op.f("ck_events_type"),
            "type IN ('add', 'use', 'discard', 'move', 'set_expiry', 'set_weight', 'set_left',"
            " 'correct', 'undo')",
        )

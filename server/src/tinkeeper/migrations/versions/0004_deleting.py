"""deleting products and parent products"""

import sqlalchemy as sa
from alembic import op

from tinkeeper import schema

revision = "households_0004"
down_revision = "households_0003"


def upgrade() -> None:
    with op.batch_alter_table("parents") as batch_op:
        batch_op.add_column(
            sa.Column("deleted_at", schema.UtcDateTime(timezone=True), nullable=True)
        )
        batch_op.alter_column("default_location_id", existing_type=sa.Uuid(), nullable=True)
        batch_op.create_check_constraint(
            op.f("ck_parents_default_location"),
            "default_location_id IS NOT NULL OR deleted_at IS NOT NULL",
        )
        batch_op.drop_constraint(op.f("uq_parents_household_id_name_key"), type_="unique")
    with op.batch_alter_table("parents") as batch_op:
        batch_op.create_index(
            "ix_parents_name",
            ["household_id", "name_key"],
            unique=True,
            sqlite_where=sa.text("deleted_at IS NULL"),
            postgresql_where=sa.text("deleted_at IS NULL"),
        )

    with op.batch_alter_table("products") as batch_op:
        batch_op.add_column(
            sa.Column("deleted_at", schema.UtcDateTime(timezone=True), nullable=True)
        )

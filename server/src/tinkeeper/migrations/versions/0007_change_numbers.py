"""the number of a household, commands, and what is gone"""

import sqlalchemy as sa
from alembic import op

from tinkeeper import schema

revision = "households_0007"
down_revision = "households_0005"


def upgrade() -> None:
    # The defaults are only for the rows that are there already.
    zero = sa.text("0")
    with op.batch_alter_table("households") as batch_op:
        batch_op.add_column(
            sa.Column("change", sa.BigInteger(), nullable=False, server_default=zero)
        )
    for table in ("users", "locations", "parents", "products", "lots", "events", "inbox"):
        with op.batch_alter_table(table) as batch_op:
            batch_op.add_column(
                sa.Column("changed", sa.BigInteger(), nullable=False, server_default=zero)
            )
    with op.batch_alter_table("events") as batch_op:
        batch_op.add_column(sa.Column("made_at", schema.UtcDateTime(timezone=True)))

    op.execute("UPDATE events SET made_at = created_at")

    with op.batch_alter_table("households") as batch_op:
        batch_op.alter_column("change", server_default=None)
    for table in ("users", "locations", "parents", "products", "lots", "inbox"):
        with op.batch_alter_table(table) as batch_op:
            batch_op.alter_column("changed", server_default=None)
            batch_op.create_index(f"ix_{table}_changed", ["household_id", "changed"])
    with op.batch_alter_table("events") as batch_op:
        batch_op.alter_column("changed", server_default=None)
        batch_op.alter_column("made_at", nullable=False)
        batch_op.drop_column("request")
        batch_op.drop_index("ix_events_household")
        batch_op.drop_index("ix_events_product")
    with op.batch_alter_table("events") as batch_op:
        order = ["made_at", "changed", "id"]
        batch_op.create_index("ix_events_changed", ["household_id", "changed"])
        batch_op.create_index("ix_events_household", ["household_id", *order])
        batch_op.create_index("ix_events_product", ["household_id", "product_id", *order])

    op.create_table(
        "commands",
        sa.Column("household_id", sa.Uuid(), nullable=False),
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.Column("user_id", sa.Uuid(), nullable=False),
        sa.Column("content", sa.JSON(), nullable=False),
        sa.Column("created_at", schema.UtcDateTime(timezone=True), nullable=False),
        sa.PrimaryKeyConstraint("household_id", "id", name=op.f("pk_commands")),
        sa.ForeignKeyConstraint(
            ["household_id", "user_id"],
            ["users.household_id", "users.id"],
            name=op.f("fk_commands_household_id_user_id"),
        ),
    )
    op.create_table(
        "gone",
        sa.Column("household_id", sa.Uuid(), nullable=False),
        sa.Column("thing", sa.String(), nullable=False),
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.Column("became", sa.Uuid(), nullable=True),
        sa.Column("changed", sa.BigInteger(), nullable=False),
        sa.PrimaryKeyConstraint("household_id", "thing", "id", name=op.f("pk_gone")),
        sa.CheckConstraint(
            "thing IN ('location', 'parent', 'product')", name=op.f("ck_gone_thing")
        ),
    )
    op.create_index("ix_gone_changed", "gone", ["household_id", "changed"])

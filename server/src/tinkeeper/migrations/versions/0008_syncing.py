"""what syncing needs: answers to commands, who made an event, and positions"""

from uuid import uuid4

import sqlalchemy as sa
from alembic import op

from tinkeeper import schema

revision = "households_0008"
down_revision = "households_0007"


def upgrade() -> None:
    positions = op.create_table(
        "positions",
        sa.Column("household_id", sa.Uuid(), nullable=False),
        sa.Column("change", sa.BigInteger(), nullable=False),
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.PrimaryKeyConstraint("household_id", "change", name=op.f("pk_positions")),
        sa.ForeignKeyConstraint(
            ["household_id"], ["households.id"], name=op.f("fk_positions_household_id")
        ),
    )
    households = sa.table("households", sa.column("id", sa.Uuid()), sa.column("change"))
    query = sa.select(households).where(households.c.change > 0)
    for household_id, change in op.get_bind().execute(query).all():
        op.execute(positions.insert().values(household_id=household_id, change=change, id=uuid4()))

    with op.batch_alter_table("commands") as batch_op:
        batch_op.add_column(sa.Column("refusal_code", sa.String()))
        batch_op.add_column(sa.Column("refusal_message", sa.String()))
        batch_op.add_column(sa.Column("made_at", schema.UtcDateTime(timezone=True)))
    op.execute("UPDATE commands SET made_at = created_at")
    with op.batch_alter_table("commands") as batch_op:
        batch_op.alter_column("made_at", nullable=False)
        batch_op.create_check_constraint(
            "refusal", "(refusal_code IS NULL) = (refusal_message IS NULL)"
        )

    # The default is only for the rows that are there already.
    with op.batch_alter_table("events") as batch_op:
        batch_op.add_column(sa.Column("device_id", sa.Uuid()))
        batch_op.add_column(
            sa.Column("short", sa.Integer(), nullable=False, server_default=sa.text("0"))
        )
    with op.batch_alter_table("events") as batch_op:
        batch_op.alter_column("short", server_default=None)
        batch_op.create_check_constraint("short", "short >= 0")

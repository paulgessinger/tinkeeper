"""changing the expiry date of items in stock"""

from alembic import op

revision = "households_0002"
down_revision = "households_0001"


def upgrade() -> None:
    with op.batch_alter_table("events") as batch_op:
        batch_op.drop_constraint(op.f("ck_events_type"), type_="check")
        batch_op.create_check_constraint(
            op.f("ck_events_type"),
            "type IN ('add', 'use', 'discard', 'move', 'set_expiry', 'correct', 'undo')",
        )

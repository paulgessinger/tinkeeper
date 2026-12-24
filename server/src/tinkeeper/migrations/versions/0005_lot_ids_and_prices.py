"""computed ids of lots, and prices of what was put in"""

import sqlalchemy as sa
from alembic import op

from tinkeeper import schema

revision = "households_0005"
down_revision = "households_0004"


def upgrade() -> None:
    with op.batch_alter_table("events") as batch_op:
        batch_op.add_column(sa.Column("price", sa.Float(), nullable=True))
        batch_op.add_column(sa.Column("currency", sa.String(), nullable=True))
        batch_op.add_column(sa.Column("receipt_line_id", sa.Uuid(), nullable=True))
        batch_op.create_check_constraint(op.f("ck_events_price_value"), "price >= 0")
        batch_op.create_check_constraint(
            op.f("ck_events_price"), "(price IS NULL) = (currency IS NULL)"
        )

    # They were random. References are only checked after all migrations.
    db = op.get_bind()
    lots = sa.table(
        "lots",
        sa.column("household_id", sa.Uuid()),
        sa.column("id", sa.Uuid()),
        sa.column("product_id", sa.Uuid()),
        sa.column("location_id", sa.Uuid()),
        sa.column("expires_on", sa.Date()),
        sa.column("weight", sa.Integer()),
    )
    changes = sa.table(
        "event_changes", sa.column("household_id", sa.Uuid()), sa.column("lot_id", sa.Uuid())
    )
    for row in db.execute(sa.select(lots)).all():
        new_id = schema.id_of_lot(row.product_id, row.location_id, row.expires_on, row.weight)
        for table, column in ((lots, lots.c.id), (changes, changes.c.lot_id)):
            this = (table.c.household_id == row.household_id) & (column == row.id)
            db.execute(sa.update(table).where(this).values({column.name: new_id}))

"""Lines of receipts marked by the events that put them in, in the transaction of the event.

``rules._store_event`` calls these, so they import nothing that imports the rules.
See "Receipts" in ``docs/design.md``.
"""

from uuid import UUID

from sqlalchemy import Connection, insert, select, update
from sqlalchemy.exc import IntegrityError

from tinkeeper.clock import now
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.receipts import link_key
from tinkeeper.schema import in_household, one, receipt_lines, receipt_links, receipts


def put_in_receipt_line(
    db: Connection, household_id: UUID, line_id: UUID, event_id: UUID, product_id: UUID
) -> None:
    """The line is done with this "add", and leads to this product the next time."""
    line = db.execute(
        select(receipt_lines.c.text, receipts.c.chain)
        .join(
            receipts,
            (receipts.c.household_id == receipt_lines.c.household_id)
            & (receipts.c.id == receipt_lines.c.receipt_id),
        )
        .where(
            one(receipt_lines, household_id, line_id),
            in_household(receipts, household_id),
            receipt_lines.c.kind == "item",
        )
    ).one_or_none()
    if line is None:
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This line of a receipt does not exist")
    marked = db.execute(
        update(receipt_lines)
        .where(
            one(receipt_lines, household_id, line_id),
            receipt_lines.c.event_id.is_(None),
            ~receipt_lines.c.not_food,
        )
        .values(event_id=event_id)
    )
    if marked.rowcount != 1:
        raise TinkeeperError(ErrorCode.LINE_DONE, "This line was put in or left out already")
    key = link_key(line.chain or "", line.text)
    this = in_household(receipt_links, household_id) & (receipt_links.c.key == key)
    values = {"product_id": product_id, "updated_at": now()}
    if db.execute(update(receipt_links).where(this).values(values)).rowcount == 0:
        try:
            with db.begin_nested():
                db.execute(
                    insert(receipt_links).values(household_id=household_id, key=key, **values)
                )
        except IntegrityError:
            # Someone else has just made it.
            db.execute(update(receipt_links).where(this).values(values))


def reopen_receipt_line(db: Connection, household_id: UUID, event_id: UUID) -> None:
    """Undoing the "add" of a line opens it again. The link it made stays."""
    put_in = in_household(receipt_lines, household_id) & (receipt_lines.c.event_id == event_id)
    db.execute(update(receipt_lines).where(put_in).values(event_id=None))

"""Commands of phones, which can be old. What is done with them is tested in `rules/tests/late.rs`,
and here that everything the rules need is loaded, and that all of what comes out is stored."""

from collections.abc import Callable
from datetime import timedelta
from typing import Any
from uuid import UUID, uuid4

import pytest
from conftest import lot_of
from household_guard import NotNumbered
from sqlalchemy import Connection, func, insert, select, update
from test_households import add_user
from tinkeeper_rules import NotUnderstood

from tinkeeper import kept, products, receipt_store, rules, stock
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import transaction
from tinkeeper.demo import CELLAR, FREEZER, HOUSEHOLD_ID, PANTRY, USER_ID, demo_id
from tinkeeper.errors import TinkeeperError
from tinkeeper.households import create_household
from tinkeeper.models import AddRequest, MoveRequest, ReceiptCreate, TakeRequest, UndoRequest, User
from tinkeeper.rules import Refusal
from tinkeeper.schema import (
    WITH_DELETED,
    commands,
    event_changes,
    events,
    gone,
    households,
    in_household,
    inbox,
    locations,
    metadata,
    positions,
)
from tinkeeper.schema import products as products_table

DEMO = User(id=USER_ID, name="Demo", is_admin=False)
MINE, OTHER = uuid4(), uuid4()
JUICE = demo_id("Rauch Apple juice")
OIL = demo_id("Olive oil")


@pytest.fixture(autouse=True)
def loads_again(monkeypatch: pytest.MonkeyPatch) -> None:
    """Whatever is only in memory is noticed."""

    def forget(*_: object) -> None:
        pass

    monkeypatch.setattr(kept, "put", forget)


def number(db: Connection) -> int:
    db.rollback()
    return db.scalars(select(households.c.change).where(households.c.id == HOUSEHOLD_ID)).one()


def send(
    db: Connection,
    content: dict[str, Any],
    *,
    seen: int | None = None,
    phone: UUID = MINE,
    command_id: UUID | None = None,
    made_at: str | None = None,
) -> tuple[UUID, Refusal | None]:
    command_id = command_id or uuid4()
    made_at = made_at or now().isoformat()
    command = {"id": str(command_id), "made_at": made_at, "seen": seen, "content": content}
    return command_id, rules.answer(db, HOUSEHOLD_ID, USER_ID, phone, command)


def done(db: Connection, content: dict[str, Any], **values: Any) -> UUID:
    command_id, refusal = send(db, content, **values)
    assert refusal is None
    return command_id


def refused(db: Connection, content: dict[str, Any], code: str, **values: Any) -> UUID:
    """Nothing but the refusal is stored."""
    before = everything(db)
    command_id, refusal = send(db, content, **values)
    assert refusal is not None
    assert refusal.code == code
    assert everything(db) == before
    return command_id


def everything(db: Connection) -> dict[str, list[Any]]:
    db.rollback()
    return {
        table.name: sorted(map(repr, db.execute(select(table))))
        for table in metadata.sorted_tables
        if table is not commands
    }


def lot(product_id: UUID, location_id: UUID = PANTRY) -> dict[str, str]:
    return {"product_id": str(product_id), "location_id": str(location_id)}


def add(product_id: UUID, count: int = 1, location_id: UUID = PANTRY) -> dict[str, Any]:
    return {"type": "add", **lot(product_id, location_id), "count": count}


def use(product_id: UUID, count: int = 1, location_id: UUID = PANTRY) -> dict[str, Any]:
    return {"type": "use", "lot": lot(product_id, location_id), "count": count}


def move(product_id: UUID, count: int, there: UUID, here: UUID = PANTRY) -> dict[str, Any]:
    return {
        "type": "move",
        "lot": lot(product_id, here),
        "count": count,
        "location_id": str(there),
    }


@pytest.fixture
def new_product(db: Connection) -> UUID:
    """Without anything at home."""
    product_id = uuid4()
    done(
        db,
        {
            "type": "create_product",
            "product_id": str(product_id),
            "parent_id": str(OIL),
            "barcode": {"code": "96385074", "items_per_scan": 2},
            "edits": {"name": "New"},
        },
    )
    return product_id


def counts(db: Connection, product_id: UUID) -> dict[UUID, int]:
    db.rollback()
    (product,) = products.get_products(db, HOUSEHOLD_ID, [product_id])
    return {lot.location_id: lot.count for lot in product.lots}


def stored(db: Connection, command_id: UUID) -> Any:
    return db.execute(select(commands).where(commands.c.id == command_id)).one()


def test_what_was_done_is_stored(db: Connection, new_product: UUID) -> None:
    before = number(db)
    command_id = done(db, add(new_product, 3), made_at="2026-12-20T10:00:00Z")
    assert number(db) == before + 1
    event = db.execute(select(events).where(events.c.id == command_id)).one()
    assert (event.device_id, event.user_id, event.short) == (MINE, USER_ID, 0)
    assert event.made_at.isoformat() == "2026-12-20T10:00:00+00:00"
    assert event.changed == before + 1
    command = stored(db, command_id)
    assert command.made_at == event.made_at < command.created_at == event.created_at
    assert (command.user_id, command.refusal_code) == (USER_ID, None)

    after = everything(db)
    done(db, add(new_product, 3), command_id=command_id)
    refused(db, add(new_product, 4), "id_reused", command_id=command_id)
    assert everything(db) == after


def test_refusals_are_stored(db: Connection, new_product: UUID) -> None:
    done(db, add(new_product, 1))
    done(db, add(new_product, 1, CELLAR))
    before = number(db)
    command_id = refused(db, use(new_product, 2), "not_enough_stock", seen=before)
    command = stored(db, command_id)
    assert command.refusal_code == "not_enough_stock"
    assert command.refusal_message == "There are not that many left"
    # By now it would be possible, but the answer stays the same, also with today's routes.
    done(db, add(new_product, 1))
    refused(db, use(new_product, 2), "not_enough_stock", command_id=command_id)
    (product,) = products.get_products(db, HOUSEHOLD_ID, [new_product])
    here = next(lot.id for lot in product.lots if lot.location_id == PANTRY)
    with pytest.raises(TinkeeperError, match="not that many"):
        again = TakeRequest(type="use", id=command_id, lot_id=here, count=2)
        stock.record_event(db, HOUSEHOLD_ID, DEMO, again)
    # Undoing it does nothing, as it did nothing itself.
    done(db, {"type": "undo", "event_id": str(command_id)})


def test_refusals_on_the_web_are_not_stored(db: Connection) -> None:
    request = TakeRequest(type="use", id=uuid4(), lot_id=lot_of(1, 0), count=99)
    before = everything(db)
    with pytest.raises(TinkeeperError):
        stock.record_event(db, HOUSEHOLD_ID, DEMO, request)
    assert everything(db) == before
    assert db.scalar(select(func.count()).select_from(commands)) == 0
    stock.record_event(db, HOUSEHOLD_ID, DEMO, request.model_copy(update={"count": 1}))


def test_what_is_not_understood_is_not_stored(db: Connection) -> None:
    before = everything(db)
    for content in ({"type": "freeze"}, use(JUICE) | {"partly": True}):
        with pytest.raises(NotUnderstood):
            send(db, content)
    assert everything(db) == before
    assert db.scalar(select(func.count()).select_from(commands)) == 0


def test_the_last_one_twice(db: Connection, new_product: UUID) -> None:
    done(db, add(new_product, 1))
    known = number(db)
    first = done(db, use(new_product), seen=known, phone=OTHER)
    too_late = done(db, use(new_product), seen=known)
    event = db.execute(select(events).where(events.c.id == too_late)).one()
    assert event.short == 1
    changes = select(event_changes).where(event_changes.c.event_id == too_late)
    assert db.execute(changes).all() == []
    # It is known, but there is nothing to show.
    history = stock.get_history(db, HOUSEHOLD_ID, None, 200).events
    assert history[0].id == first
    assert too_late not in [event.id for event in history]
    assert stock.find_change(db, HOUSEHOLD_ID, too_late) is None
    last = stock.get_parent(db, HOUSEHOLD_ID, OIL).last_event
    assert last is not None and last.id == first
    done(db, {"type": "undo", "event_id": str(too_late)})
    assert counts(db, new_product) == {}


def test_half_of_it_is_gone(db: Connection, new_product: UUID) -> None:
    done(db, add(new_product, 3))
    known = number(db)
    done(db, use(new_product, 2), seen=known, phone=OTHER)
    command_id = done(db, use(new_product, 2), seen=known)
    event = stock.find_change(db, HOUSEHOLD_ID, command_id)
    assert event is not None and event.delta == -1
    assert counts(db, new_product) == {}


def test_history_goes_on_after_what_is_not_shown(db: Connection, new_product: UUID) -> None:
    done(db, add(new_product, 1))
    known = number(db)
    done(db, use(new_product), seen=known, phone=OTHER)
    for _ in range(5):
        done(db, use(new_product), seen=known)
    page = stock.get_history(db, HOUSEHOLD_ID, None, 1)
    assert len(page.events) == 1
    assert page.next_before is not None
    assert len(stock.get_history(db, HOUSEHOLD_ID, page.next_before, 1).events) == 1


def test_follows_what_others_moved(db: Connection, new_product: UUID) -> None:
    done(db, add(new_product, 2))
    known = number(db)
    done(db, move(new_product, 2, CELLAR), phone=OTHER)
    done(db, move(new_product, 2, FREEZER, CELLAR), phone=OTHER)
    done(db, use(new_product), seen=known)
    assert counts(db, new_product) == {FREEZER: 1}
    # With a phone that knows it, or has moved them itself, others are meant.
    refused(db, use(new_product), "not_enough_stock", seen=number(db))
    refused(db, use(new_product), "not_enough_stock", seen=known, phone=OTHER)


def test_does_not_follow_what_was_moved_back(db: Connection, new_product: UUID) -> None:
    done(db, add(new_product, 1))
    known = number(db)
    moved = done(db, move(new_product, 1, CELLAR), phone=OTHER)
    done(db, {"type": "undo", "event_id": str(moved)}, phone=OTHER)
    done(db, use(new_product), phone=OTHER)
    done(db, add(new_product, 1, CELLAR), phone=OTHER)
    refused(db, use(new_product), "not_enough_stock", seen=known)


def test_follows_what_somebody_moved_on_the_web(db: Connection, new_product: UUID) -> None:
    done(db, add(new_product, 1))
    known = number(db)
    (product,) = products.get_products(db, HOUSEHOLD_ID, [new_product])
    request = MoveRequest(
        type="move", id=uuid4(), lot_id=product.lots[0].id, location_id=CELLAR, count=1
    )
    stock.record_event(db, HOUSEHOLD_ID, DEMO, request)
    done(db, use(new_product), seen=known)
    assert counts(db, new_product) == {}


def test_undoes_what_others_moved(db: Connection, new_product: UUID) -> None:
    added = done(db, add(new_product, 2))
    known = number(db)
    done(db, move(new_product, 2, CELLAR), phone=OTHER)
    undone = done(db, {"type": "undo", "event_id": str(added)}, seen=known)
    assert counts(db, new_product) == {}
    # Once is enough, for phones. Somebody who is waiting is told.
    again = done(db, {"type": "undo", "event_id": str(added)}, seen=known, phone=OTHER)
    assert stored(db, again).refusal_code is None
    query = select(events.c.id).where(events.c.undoes == added)
    assert db.scalars(query).all() == [undone]
    request = UndoRequest(type="undo", id=again, event_id=added)
    with pytest.raises(TinkeeperError, match="does not exist"):
        stock.record_event(db, HOUSEHOLD_ID, DEMO, request)


def test_sorting_out_the_same_scan(db: Connection, new_product: UUID) -> None:
    item = str(uuid4())
    done(db, {"type": "add_to_inbox", "item_id": item, "code": "96385074", "scans": 1})
    resolve = {"type": "resolve_inbox", "item_id": item, **lot(new_product)}
    first = done(db, resolve)
    done(db, resolve, phone=OTHER)
    assert counts(db, new_product) == {PANTRY: 2}
    refused(db, resolve | lot(JUICE), "already_resolved", phone=OTHER)
    query = select(inbox.c.event_id).where(inbox.c.id == UUID(item))
    assert db.scalars(query).one() == first


def test_the_same_product_twice(db: Connection, new_product: UUID) -> None:
    twin = uuid4()
    done(
        db,
        {
            "type": "create_product",
            "product_id": str(twin),
            "parent_id": str(OIL),
            "barcode": {"code": "96385074", "items_per_scan": 1},
        },
        phone=OTHER,
    )
    done(db, add(twin, 2), phone=OTHER)
    assert counts(db, new_product) == {PANTRY: 2}
    row = db.execute(select(gone)).one()
    assert (row.thing, row.id, row.became, row.changed) == (
        "product",
        twin,
        new_product,
        number(db) - 1,
    )


def names_of_locations(db: Connection) -> dict[UUID, str]:
    return {row.id: row.name for row in db.execute(select(locations))}


def test_locations(db: Connection, new_product: UUID) -> None:
    """Two phones change them, and a third thing happens meanwhile."""
    attic, twin = uuid4(), uuid4()
    new = {"type": "create_location", "location_id": str(attic), "name": "Attic"}
    command_id = done(db, new)
    before = number(db)
    # Again, under the same id and under another one
    done(db, new, command_id=command_id)
    done(db, new)
    assert number(db) == before
    assert names_of_locations(db)[attic] == "Attic"

    # The other had the same idea without a connection, and has put something there already.
    done(db, new | {"location_id": str(twin), "name": "attic"}, phone=OTHER)
    row = db.execute(select(gone).where(gone.c.id == twin)).one()
    assert (row.thing, row.became) == ("location", attic)
    done(db, add(new_product, location_id=twin), phone=OTHER)
    assert counts(db, new_product) == {attic: 1}

    rename = {"type": "rename_location", "location_id": str(attic), "name": "Loft"}
    done(db, rename)
    taken = refused(db, rename | {"name": "pantry"}, "name_taken")
    refused(db, rename | {"name": "pantry"}, "name_taken", command_id=taken)
    assert names_of_locations(db)[attic] == "Loft"
    # Somebody has put something in meanwhile, so it stays.
    done(db, {"type": "delete_location", "location_id": str(attic)})
    assert names_of_locations(db)[attic] == "Loft"


def test_a_location_is_deleted_meanwhile(db: Connection, new_product: UUID) -> None:
    shed = uuid4()
    done(db, {"type": "create_location", "location_id": str(shed), "name": "Shed"})
    delete = {"type": "delete_location", "location_id": str(shed)}
    command_id = done(db, delete)
    done(db, delete, command_id=command_id)
    done(db, delete, phone=OTHER)
    done(db, {"type": "rename_location", "location_id": str(shed), "name": "Hut"}, phone=OTHER)
    refused(db, add(new_product, location_id=shed), "not_found", phone=OTHER)
    assert shed not in names_of_locations(db)
    assert counts(db, new_product) == {}


def test_the_last_location(db: Connection) -> None:
    with transaction(db):
        household_id = create_household(db, "Small")
        user_id = add_user(db, household_id)
    in_small = in_household(locations, household_id)
    *others, last = db.scalars(select(locations.c.id).where(in_small)).all()

    def delete(location_id: UUID) -> Refusal | None:
        content = {"type": "delete_location", "location_id": str(location_id)}
        command = {"id": str(uuid4()), "made_at": now().isoformat(), "content": content}
        return rules.answer(db, household_id, user_id, MINE, command)

    assert [delete(location_id) for location_id in others] == [None] * len(others)
    refusal = delete(last)
    assert refusal is not None
    assert refusal.code == "last_location"
    assert db.scalars(select(locations.c.id).where(in_small)).all() == [last]


def test_lines_of_receipts(db: Connection, settings: Settings, new_product: UUID) -> None:
    line_id = uuid4()
    line = {"id": line_id, "kind": "item", "text": "SAFT", "amount": 150}
    receipt = ReceiptCreate.model_validate({"id": uuid4(), "currency": "EUR", "lines": [line]})
    receipt_store.read_receipt(db, HOUSEHOLD_ID, DEMO, settings, receipt)
    price = {"value": 1.5, "currency": "EUR"}
    bought = add(new_product) | {"receipt_line_id": str(line_id), "price": price}
    unknown = refused(db, bought | {"receipt_line_id": str(uuid4())}, "not_found")
    assert stored(db, unknown).refusal_message == "This line of a receipt does not exist"

    command_id = done(db, bought)
    assert counts(db, new_product) == {PANTRY: 1}
    twice = refused(db, bought, "line_done", phone=OTHER)
    refused(db, bought, "line_done", phone=OTHER, command_id=twice)
    # Undoing it opens the line again.
    done(db, {"type": "undo", "event_id": str(command_id)})
    done(db, bought)


def test_a_clock_that_is_wrong(db: Connection, new_product: UUID) -> None:
    start = now()
    ahead = done(db, add(new_product), made_at="2099-01-01T00:00:00Z")
    behind = done(db, add(new_product), made_at="-0044-03-15T00:00:00Z")
    leap = done(db, add(new_product), made_at="2016-12-31T23:59:60.5Z")
    assert start <= stored(db, ahead).made_at <= now()
    assert stored(db, behind).made_at.year == 2000
    for command_id in (ahead, behind, leap):
        query = select(events.c.made_at).where(events.c.id == command_id)
        assert db.scalars(query).one() == stored(db, command_id).made_at
    newest = stock.get_history(db, HOUSEHOLD_ID, None, 1).events[0]
    assert newest.id == ahead


def test_a_failure_leaves_nothing(
    db: Connection, monkeypatch: pytest.MonkeyPatch, new_product: UUID
) -> None:
    def fail(*_: object) -> None:
        raise ZeroDivisionError

    before = everything(db)
    command_id = uuid4()
    with monkeypatch.context() as patch:
        patch.setattr(rules, "_finish", fail)
        with pytest.raises(ZeroDivisionError):
            send(db, add(new_product), command_id=command_id)
    assert everything(db) == before
    done(db, add(new_product), command_id=command_id)


# Numbers and positions


def test_every_number_has_a_position(db: Connection, new_product: UUID) -> None:
    done(db, add(new_product))
    stock.record_event(
        db,
        HOUSEHOLD_ID,
        DEMO,
        AddRequest(type="add", id=uuid4(), product_id=JUICE, location_id=PANTRY, count=1),
    )
    with transaction(db):
        rules.touch(db, HOUSEHOLD_ID)
        rules.touch_all_with(db, ["96385074"])
    here = select(positions).where(positions.c.household_id == HOUSEHOLD_ID)
    rows = db.execute(here.order_by(positions.c.change)).all()
    assert [row.change for row in rows] == list(range(1, number(db) + 1))
    assert len({row.id for row in rows}) == len(rows) == 5


def test_new_records_change_the_rows_with_the_barcode(db: Connection, new_product: UUID) -> None:
    item = uuid4()
    done(db, {"type": "add_to_inbox", "item_id": str(item), "code": "4006381333931", "scans": 1})
    owned = select(products_table.c.changed).where(products_table.c.id == new_product)
    waiting = select(inbox.c.changed).where(inbox.c.id == item)
    before = (db.scalar(owned), db.scalar(waiting))
    with transaction(db):
        rules.touch_all_with(db, ["96385074"])
    assert (db.scalar(owned), db.scalar(waiting)) == (number(db), before[1])
    with transaction(db):
        rules.touch_all_with(db, ["4006381333931"])
    assert (db.scalar(owned), db.scalar(waiting)) == (number(db) - 1, number(db))
    changed = select(products_table.c.id).where(products_table.c.changed >= number(db) - 1)
    assert db.scalars(changed.execution_options(**WITH_DELETED)).all() == [new_product]


def without_number(db: Connection) -> None:
    rules.touch(db, HOUSEHOLD_ID)
    db.execute(update(products_table).values(deleted_at=None))


def without_position(db: Connection) -> None:
    db.execute(update(households).values(change=households.c.change + 1))
    db.execute(insert(gone).values(household_id=HOUSEHOLD_ID, thing="parent", id=uuid4()))


@pytest.mark.parametrize("write", [without_number, without_position])
def test_guard_wants_what_phones_need(
    db: Connection, monkeypatch: pytest.MonkeyPatch, write: Callable[[Connection], None]
) -> None:
    monkeypatch.setattr("household_guard._is_from_the_server", lambda: True)
    monkeypatch.setattr("household_guard.check", lambda _: None)  # pyright: ignore[reportUnknownLambdaType, reportUnknownArgumentType]
    with pytest.raises(NotNumbered), transaction(db):
        write(db)
    db.connection.rollback()


def test_an_old_phone_has_a_lot_to_catch_up(db: Connection, new_product: UUID) -> None:
    """The dates of the history are those of the phone, the order of its arrival is not lost."""
    long_ago = (now() - timedelta(days=700)).isoformat()
    first = done(db, add(new_product, 2), made_at=long_ago)
    second = done(db, use(new_product, 1), made_at=long_ago)
    oldest = stock.get_history(db, HOUSEHOLD_ID, None, 200).events[-2:]
    assert [event.id for event in oldest] == [second, first]

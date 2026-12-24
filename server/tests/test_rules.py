"""How the rules are used. What they decide is tested in `rules/`, and by the tests of the API."""

from collections.abc import Callable
from typing import Any
from uuid import UUID, uuid4

import pytest
from conftest import lot_of
from household_guard import NotNumbered
from sqlalchemy import Connection, select, update
from sqlalchemy.exc import OperationalError
from tinkeeper_rules import Household

from tinkeeper import kept, rules, stock
from tinkeeper.db import all_or_nothing, transaction
from tinkeeper.demo import HOUSEHOLD_ID, PANTRY, USER_ID, demo_id
from tinkeeper.errors import TinkeeperError
from tinkeeper.models import AddRequest, ParentMerge, TakeRequest, User
from tinkeeper.openfoodfacts import SOURCE
from tinkeeper.schema import commands, households, source_records, users

DEMO = User(id=USER_ID, name="Demo", is_admin=False)
JUICE = demo_id("Rauch Apple juice")


def add(count: int = 1) -> AddRequest:
    return AddRequest(type="add", id=uuid4(), product_id=JUICE, location_id=PANTRY, count=count)


def record(db: Connection, request: AddRequest | TakeRequest) -> int:
    return stock.record_event(db, HOUSEHOLD_ID, DEMO, request).parent.count


def count(db: Connection) -> int:
    return stock.get_parent(db, HOUSEHOLD_ID, demo_id("Apple juice")).parent.count


def home(db: Connection) -> Household:
    db.rollback()
    return rules.household(db, HOUSEHOLD_ID)


def give_back(db: Connection) -> None:
    """After a failed commit, SQLAlchemy leaves the transaction open until this happens, which it
    does at the end of a request."""
    db.connection.rollback()


def test_stays_in_memory_until_something_changes(db: Connection) -> None:
    first = home(db)
    assert home(db) is first
    record(db, add())
    changed = home(db)
    assert changed.change == first.change + 1
    assert home(db) is changed
    # Nothing to do is no change.
    with pytest.raises(TinkeeperError):
        record(db, TakeRequest(type="use", id=uuid4(), lot_id=lot_of(1, 0), count=99))
    assert home(db) is changed


def test_a_failed_form_leaves_nothing_in_memory(db: Connection) -> None:
    before = count(db)
    with pytest.raises(ZeroDivisionError), all_or_nothing(db):
        assert record(db, add()) == before + 1
        assert count(db) == before + 1
        with pytest.raises(TinkeeperError):
            record(db, TakeRequest(type="use", id=uuid4(), lot_id=lot_of(1, 0), count=99))
        # The part that worked is still there for the next one.
        assert record(db, add()) == before + 2
        raise ZeroDivisionError
    assert count(db) == before
    assert record(db, add()) == before + 1


def test_a_failed_part_of_a_form_leaves_nothing_in_memory(db: Connection) -> None:
    before = count(db)
    with all_or_nothing(db):
        with pytest.raises(ZeroDivisionError), transaction(db):
            rules.touch(db, HOUSEHOLD_ID)
            raise ZeroDivisionError
        assert record(db, add()) == before + 1
    assert count(db) == before + 1


def test_a_failed_commit_leaves_nothing_in_memory(
    db: Connection, monkeypatch: pytest.MonkeyPatch
) -> None:
    before, first = count(db), home(db)
    db.rollback()

    def full(*_: object) -> None:
        raise OperationalError("COMMIT", {}, Exception("The disk is full"))

    with monkeypatch.context() as patch:
        patch.setattr(db.dialect, "do_commit", full)
        with pytest.raises(OperationalError):
            record(db, add())
    give_back(db)
    assert home(db) is first
    assert count(db) == before


def test_others_do_not_see_what_is_not_committed(db: Connection) -> None:
    before = count(db)
    with db.engine.connect() as other:
        with all_or_nothing(db):
            record(db, add())
            assert count(other) == before
        # Their snapshot is from before, so they still have the old one, and nobody gets it.
        assert count(other) == before
        assert count(db) == before + 1
        other.rollback()
        assert count(other) == before + 1


def test_only_some_households_stay(db: Connection, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(kept, "MOST", 1)
    home(db)
    kept.put(db.engine, {uuid4(): Household.load("[]", 0)})
    assert kept.get(db.engine, HOUSEHOLD_ID) is None


def test_sent_again(db: Connection) -> None:
    request = add(3)
    first = stock.record_event(db, HOUSEHOLD_ID, DEMO, request)
    number = home(db).change
    again = stock.record_event(db, HOUSEHOLD_ID, DEMO, request)
    assert (first.replayed, again.replayed, home(db).change) == (False, True, number)
    stored = db.execute(select(commands).where(commands.c.id == request.id)).one()
    assert (stored.user_id, stored.content["count"]) == (USER_ID, 3)


def test_what_became_another_is_still_found(db: Connection) -> None:
    juice, oil, eggs = demo_id("Apple juice"), demo_id("Olive oil"), demo_id("Eggs")
    stock.merge_parent(db, HOUSEHOLD_ID, juice, ParentMerge(into_id=oil))
    kept.clear()
    # Somebody who does not know about it merges eggs into the juice.
    merged = stock.merge_parent(db, HOUSEHOLD_ID, eggs, ParentMerge(into_id=juice))
    assert merged.id == oil
    with pytest.raises(TinkeeperError, match="does not exist"):
        stock.get_parent(db, HOUSEHOLD_ID, juice)


def write_name(db: Connection) -> None:
    db.execute(
        update(users).where(users.c.household_id == HOUSEHOLD_ID).values(name="Other", changed=1)
    )


def write_record(db: Connection) -> None:
    db.execute(update(source_records).where(source_records.c.source == SOURCE).values(payload={}))


@pytest.mark.parametrize("write", [write_name, write_record])
def test_guard_wants_a_new_number(
    db: Connection, monkeypatch: pytest.MonkeyPatch, write: Callable[[Connection], Any]
) -> None:
    monkeypatch.setattr("household_guard._is_from_the_server", lambda: True)
    with pytest.raises(NotNumbered), transaction(db):
        write(db)
    give_back(db)
    with transaction(db):
        write(db)
        rules.touch(db, HOUSEHOLD_ID)


def test_new_product_data_reaches_the_households_that_have_it(db: Connection) -> None:
    code = stock.get_lot(db, HOUSEHOLD_ID, lot_of(3, 0))[1].barcodes[0].code
    number = select(households.c.change).where(households.c.id == HOUSEHOLD_ID)
    before = db.scalar(number)
    with transaction(db):
        rules.touch_all_with(db, ["3017620422003"])
    assert db.scalar(number) == before
    with transaction(db):
        rules.touch_all_with(db, [code])
    assert db.scalar(number) != before


def test_unknown_household(db: Connection) -> None:
    with pytest.raises(TinkeeperError, match="does not exist"):
        rules.household(db, UUID(int=1))


def test_changes_of_the_same_second_stay_in_order(db: Connection) -> None:
    """Many changes in the same second."""
    requests = [add() for _ in range(5)]
    for request in requests:
        record(db, request)
    history = stock.get_history(db, HOUSEHOLD_ID, None, 3)
    older = stock.get_history(db, HOUSEHOLD_ID, history.next_before, 2)
    shown = [event.id for event in (*history.events, *older.events)]
    assert shown == [request.id for request in reversed(requests)]

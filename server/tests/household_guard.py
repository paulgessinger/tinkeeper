"""Refuses statements that could touch the data of another household, or what was deleted.

Every household table in a statement has to be tied to one household: by comparing its
``household_id`` with a value, or with that of another table that is tied to one. Inserts are
not checked, because the column cannot be empty.

Every table with ``deleted_at`` has to be limited to what is not deleted.

Also refuses to commit a change of what the rules know of a household without a new number for
the household, or other requests would go on with what they have in memory. Rows that have a
``changed`` need that number too, and the number an entry in ``positions``, or phones would not
get what has changed.
"""

import sys
from collections.abc import Generator, Iterator
from contextlib import contextmanager
from pathlib import Path
from typing import Any, cast

from sqlalchemy import BindParameter, Connection, Engine, UpdateBase, event
from sqlalchemy.sql import operators
from sqlalchemy.sql.elements import (
    BinaryExpression,
    BooleanClauseList,
    ColumnClause,
    Grouping,
    Null,
)
from sqlalchemy.sql.selectable import Alias, FromClause, Join, Select, TableClause
from sqlalchemy.sql.visitors import Visitable

import tinkeeper
from tinkeeper import kept
from tinkeeper.schema import (
    ALL_HOUSEHOLDS,
    WITH_DELETED,
    barcodes,
    households,
    metadata,
    positions,
    product_edits,
    source_records,
    users,
)

SOURCE = str(Path(tinkeeper.__file__).parent)
MIGRATIONS = str(Path(SOURCE) / "migrations")
TESTS = str(Path(__file__).parent)


class Unscoped(AssertionError):
    pass


class FindsDeleted(AssertionError):
    pass


class NotNumbered(AssertionError):
    pass


NUMBERED = {
    *(table for table in metadata.tables.values() if "changed" in table.c),
    *(barcodes, product_edits, source_records),
}


KEPT = ("numbered", "not_numbered")
"""What is remembered with the connection, until the end of the transaction."""


def _check_numbered(db: Connection, statement: Any) -> None:
    """Remembers what was changed, until the end of the transaction."""
    if not isinstance(statement, UpdateBase):
        return
    table = cast(Any, statement).table
    columns = set(statement.compile().params)
    # `touch_all_with` may find that no household has the barcode.
    for_all = ALL_HOUSEHOLDS.items() <= _options(statement)
    if table is positions or (table is households and (for_all or not statement.is_update)):
        db.info["numbered"] = True
    # Of members, the rules only know the name.
    elif table in NUMBERED and (table is not users or "name" in columns):
        db.info.setdefault("not_numbered", str(statement))
        if statement.is_update and "changed" in table.c and "changed" not in columns:
            raise NotNumbered(f"This row needs the number in `changed`\n{statement}")


def check(statement: Any) -> None:
    if not isinstance(statement, Visitable) or ALL_HOUSEHOLDS.items() <= _options(statement):
        return
    _walk(statement, frozenset(), WITH_DELETED.items() <= _options(statement))


def _options(statement: Any) -> Any:
    return statement.get_execution_options().items()


def _walk(element: Any, outer: frozenset[FromClause], with_deleted: bool) -> None:
    tables, conditions = _parts(element)
    # A subquery can refer to tables around it, which are checked there.
    own = (tables - outer) or tables
    if own:
        _check_tables(element, own, conditions, outer)
        if not with_deleted:
            _check_deleted(element, own, conditions)
    for child in element.get_children():
        _walk(child, outer | tables, with_deleted)


def _parts(element: Any) -> tuple[frozenset[FromClause], list[Any]]:
    if isinstance(element, Select):
        select = cast(Select[Any], element)
        sources, where = list(select.get_final_froms()), select.whereclause
    elif getattr(element, "is_update", False) or getattr(element, "is_delete", False):
        sources, where = [element.table], element.whereclause
    else:
        return frozenset(), []
    tables: set[FromClause] = set()
    conditions = list(_conjuncts(where))
    while sources:
        source = sources.pop()
        if isinstance(source, Join):
            sources += [source.left, source.right]
            # The condition of an outer join limits its right side only. The left side has to
            # be tied by something else, which it is, or it would not be tied to the right.
            conditions += _conjuncts(source.onclause)
        elif isinstance(source, TableClause | Alias):
            tables.add(cast(FromClause, source))
    return frozenset(tables), conditions


def _conjuncts(condition: Any) -> Iterator[Any]:
    """What always has to be true. Something inside an OR does not count."""
    if isinstance(condition, Grouping):
        yield from _conjuncts(cast(Any, condition).element)
    elif isinstance(condition, BooleanClauseList) and condition.operator is operators.and_:
        for clause in condition.clauses:
            yield from _conjuncts(clause)
    elif condition is not None:
        yield condition


def _check_tables(
    element: Any, tables: frozenset[FromClause], conditions: list[Any], outer: frozenset[FromClause]
) -> None:
    waiting = {table for table in tables if "household_id" in table.c}
    pairs: list[tuple[FromClause, object]] = []
    for condition in conditions:
        if isinstance(condition, BinaryExpression) and condition.operator is operators.eq:
            sides = [cast(Any, condition).left, cast(Any, condition).right]
            for this, other in (sides, sides[::-1]):
                if _is_household(this):
                    tied = other.table if _is_household(other) else None
                    if tied is not None or isinstance(other, BindParameter):
                        pairs.append((this.table, tied))
    done = True
    while done:
        done = {
            table
            for table, tied in pairs
            if table in waiting
            and (tied is None or (tied not in waiting and tied in tables | outer))
        }
        waiting -= done
    if waiting:
        names = ", ".join(sorted(str(table) for table in waiting))
        raise Unscoped(f"Not limited to one household: {names}\n{element}")


def _check_deleted(element: Any, tables: frozenset[FromClause], conditions: list[Any]) -> None:
    left_out = {
        cast(Any, condition).left.table
        for condition in conditions
        if isinstance(condition, BinaryExpression)
        and condition.operator is operators.is_
        and isinstance(cast(Any, condition).right, Null)
        and getattr(cast(Any, condition).left, "name", None) == "deleted_at"
    }
    finds = {table for table in tables if "deleted_at" in table.c} - left_out
    if finds:
        names = ", ".join(sorted(str(table) for table in finds))
        raise FindsDeleted(f"Also finds what was deleted: {names}\n{element}")


def _is_household(side: Any) -> bool:
    return isinstance(side, ColumnClause) and side.name == "household_id"


def _is_from_the_server() -> bool:
    """Tests may look at everything, and migrations have to."""
    frame = sys._getframe(1)  # pyright: ignore[reportPrivateUsage]
    while frame is not None:
        name = frame.f_code.co_filename
        if name != __file__ and name.startswith((SOURCE, TESTS)):
            return name.startswith(SOURCE) and not name.startswith(MIGRATIONS)
        frame = frame.f_back
    return False


@contextmanager
def refuse_unscoped_statements() -> Generator[None]:
    def before_execute(db: Connection, statement: Any, *_: object) -> None:
        if _is_from_the_server():
            check(statement)
            _check_numbered(db, statement)
        elif isinstance(statement, UpdateBase):
            # Tests change rows without a new number.
            kept.clear()

    def commit(db: Connection) -> None:
        numbered, statement = db.info.pop("numbered", False), db.info.pop("not_numbered", None)
        if statement and not numbered:
            raise NotNumbered(f"The household needs a new number, see rules.py\n{statement}")

    def rollback(db: Connection) -> None:
        for key in KEPT:
            db.info.pop(key, None)

    # What was undone to a savepoint is as if it had never happened.
    def savepoint(db: Connection, _: object) -> None:
        now = {key: db.info[key] for key in KEPT if key in db.info}
        db.info.setdefault("savepoints", []).append(now)

    def release_savepoint(db: Connection, *_: object) -> None:
        db.info["savepoints"].pop()

    def rollback_savepoint(db: Connection, *_: object) -> None:
        rollback(db)
        db.info.update(db.info["savepoints"].pop())

    listeners = {
        "before_execute": before_execute,
        "commit": commit,
        "rollback": rollback,
        "savepoint": savepoint,
        "release_savepoint": release_savepoint,
        "rollback_savepoint": rollback_savepoint,
    }
    for name, listener in listeners.items():
        event.listen(Engine, name, listener)
    try:
        yield
    finally:
        for name, listener in listeners.items():
            event.remove(Engine, name, listener)

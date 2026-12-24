"""Households that stay in memory between requests, because loading one takes a while.

One can be used as long as its number is still the one in the database, see ``rules.py``.
"""

from collections import OrderedDict
from collections.abc import Mapping
from threading import Lock
from uuid import UUID
from weakref import WeakKeyDictionary

from sqlalchemy import Engine
from tinkeeper_rules import Household

MOST = 20
"""Of each database. The ones that were not used for the longest time are left out."""

_lock = Lock()
_kept: WeakKeyDictionary[Engine, OrderedDict[UUID, Household]] = WeakKeyDictionary()


def get(engine: Engine, household_id: UUID) -> Household | None:
    with _lock:
        households = _kept.get(engine)
        if households is None or household_id not in households:
            return None
        households.move_to_end(household_id)
        return households[household_id]


def put(engine: Engine, changed: Mapping[UUID, Household]) -> None:
    """Only what is committed, or a number could come to mean something else."""
    with _lock:
        households = _kept.setdefault(engine, OrderedDict())
        for household_id, household in changed.items():
            known = households.get(household_id)
            if known is None or known.change < household.change:
                households[household_id] = household
            households.move_to_end(household_id)
        while len(households) > MOST:
            households.popitem(last=False)


def forget(engine: Engine, household_id: UUID) -> None:
    """One that was deleted."""
    with _lock:
        _kept.get(engine, OrderedDict[UUID, Household]()).pop(household_id, None)


def clear() -> None:
    """For tests, which change the database directly."""
    with _lock:
        _kept.clear()

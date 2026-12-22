"""Stock: locations, parent products, events, history and the inbox."""

import sqlite3
from uuid import UUID

from tinkeeper.models import (
    EventRequest,
    EventResult,
    History,
    InboxCreate,
    InboxItem,
    InboxResolve,
    Location,
    LocationCreate,
    ParentCreate,
    ParentDetail,
    ParentSummary,
    ParentUpdate,
    Stock,
    User,
)


def get_stock(db: sqlite3.Connection) -> Stock:
    raise NotImplementedError


def create_location(db: sqlite3.Connection, request: LocationCreate) -> Location:
    raise NotImplementedError


def search_parents(db: sqlite3.Connection, query: str) -> list[ParentSummary]:
    """Includes parents without stock. An empty query returns all of them."""
    raise NotImplementedError


def create_parent(db: sqlite3.Connection, request: ParentCreate) -> ParentSummary:
    raise NotImplementedError


def get_parent(db: sqlite3.Connection, parent_id: UUID) -> ParentDetail:
    raise NotImplementedError


def update_parent(db: sqlite3.Connection, parent_id: UUID, request: ParentUpdate) -> ParentSummary:
    raise NotImplementedError


def record_event(db: sqlite3.Connection, user: User, request: EventRequest) -> EventResult:
    raise NotImplementedError


def get_history(db: sqlite3.Connection, before: UUID | None, limit: int) -> History:
    raise NotImplementedError


def list_inbox(db: sqlite3.Connection) -> list[InboxItem]:
    raise NotImplementedError


def add_to_inbox(db: sqlite3.Connection, user: User, request: InboxCreate) -> InboxItem:
    raise NotImplementedError


def resolve_inbox_item(
    db: sqlite3.Connection, user: User, item_id: UUID, request: InboxResolve
) -> EventResult:
    raise NotImplementedError


def discard_inbox_item(db: sqlite3.Connection, item_id: UUID) -> None:
    raise NotImplementedError

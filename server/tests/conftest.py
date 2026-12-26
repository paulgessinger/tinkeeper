import json
import re
from collections.abc import Generator
from datetime import date, timedelta
from pathlib import Path
from typing import Any, cast
from uuid import UUID, uuid4

import httpx2
import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient
from household_guard import refuse_unscoped_statements
from sqlalchemy import Connection, Engine, insert, select
from tinkeeper_rules import Household
from upstream import Upstream, running_upstream

from tinkeeper import auth, demo, kept, openfoodfacts, rules
from tinkeeper.app import create_app
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import copy_database, migrate, transaction
from tinkeeper.schema import households, sessions

TODAY = date(2026, 12, 22)
TOKEN = "app-token-of-the-demo-user"
CONTACT = "cook@example.com"


def lot_of(number: int, index: int) -> UUID:
    return demo.demo_lot(number, index, TODAY)


def scripts(html: str) -> list[str]:
    """The files of the scripts in a page. Fails for any other script, which could only come from
    something that was typed."""
    tags = re.findall(r"<script[^>]*>", html, re.IGNORECASE)
    found = [re.fullmatch(r'<script src="/static/([\w/.]+)\?v=\w+"[^>]*>', tag) for tag in tags]
    assert all(found), tags
    return [match[1] for match in found if match]


@pytest.fixture(autouse=True)
def no_downloads(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("TINKEEPER_OPENFOODFACTS_COPY", "false")


@pytest.fixture(autouse=True)
def no_upstream(monkeypatch: pytest.MonkeyPatch) -> None:
    """Nothing reaches the real Open Food Facts. Tests that need answers replace this client."""

    def refuse(request: httpx2.Request) -> httpx2.Response:
        raise httpx2.ConnectError("Not in tests", request=request)

    monkeypatch.delenv("TINKEEPER_OPENFOODFACTS_CONTACT", raising=False)
    monkeypatch.setattr(openfoodfacts, "client", openfoodfacts.Client(httpx2.MockTransport(refuse)))


@pytest.fixture(autouse=True)
def household_guard() -> Generator[None]:
    with refuse_unscoped_statements():
        yield


@pytest.fixture(autouse=True)
def fixed_today(monkeypatch: pytest.MonkeyPatch) -> None:
    """The day the demo stock was made for, or it would expire while the tests stay the same."""
    for module in ("stock", "presentation", "routes.web"):
        monkeypatch.setattr(f"tinkeeper.{module}.today", lambda: TODAY)


@pytest.fixture(scope="session")
def migrated(tmp_path_factory: pytest.TempPathFactory) -> Path:
    """An empty database. Copying it is much faster than running all migrations for each test."""
    path = tmp_path_factory.mktemp("migrated") / "empty.sqlite3"
    migrate(path)
    return path


@pytest.fixture
def settings(tmp_path: Path, migrated: Path) -> Settings:
    settings = Settings(data_dir=tmp_path, dev_login=True)
    copy_database(migrated, settings.database_path)
    return settings


@pytest.fixture
def app(settings: Settings) -> FastAPI:
    return create_app(settings)


@pytest.fixture
def db(app: FastAPI) -> Generator[Connection]:
    """The server's database, filled with the demo stock."""
    engine = cast(Engine, app.state.engine)
    with engine.connect() as connection:
        with transaction(connection):
            demo.fill(connection, TODAY)
            connection.execute(
                insert(sessions).values(
                    token_hash=auth.hash_secret(TOKEN),
                    id=uuid4(),
                    user_id=demo.USER_ID,
                    kind="app",
                    created_at=now(),
                    expires_at=now() + timedelta(days=1),
                )
            )
        yield connection
        connection.rollback()
        check_kept(connection)
    engine.dispose()


def check_kept(db: Connection) -> None:
    """What is in memory has to be what is in the database, whatever a test has done."""

    def rows(home: Household) -> list[Any]:
        # What is known about a barcode stays in memory when the barcode is removed.
        return [row for row in json.loads(home.rows()) if row["table"] != "record"]

    for household_id, number in db.execute(select(households.c.id, households.c.change)).all():
        home = kept.get(db.engine, household_id)
        if home is not None and home.change == number:
            kept.clear()
            assert rows(home) == rows(rules.household(db, household_id))


@pytest.fixture
def client(app: FastAPI, db: Connection) -> Generator[TestClient]:
    """Signed in as the demo user."""
    with TestClient(app, headers={"Authorization": f"Bearer {TOKEN}"}) as test_client:
        yield test_client


@pytest.fixture
def upstream() -> Generator[Upstream]:
    with running_upstream() as upstream:
        yield upstream

import sqlite3
from collections.abc import Generator
from datetime import date
from pathlib import Path

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from tinkeeper import auth, demo
from tinkeeper.app import create_app
from tinkeeper.config import Settings
from tinkeeper.db import connect, transaction

TODAY = date(2026, 12, 22)
TOKEN = "app-token-of-the-demo-user"


@pytest.fixture
def settings(tmp_path: Path) -> Settings:
    return Settings(data_dir=tmp_path, dev_login=True)


@pytest.fixture
def app(settings: Settings) -> FastAPI:
    return create_app(settings)


@pytest.fixture
def db(app: FastAPI, settings: Settings) -> Generator[sqlite3.Connection]:
    """The server's database, filled with the demo stock."""
    connection = connect(settings.database_path)
    with transaction(connection):
        demo.fill(connection, TODAY)
        connection.execute(
            "INSERT INTO sessions VALUES (?, ?, 'app', '2026-01-01', '9999-01-01')",
            (auth.hash_secret(TOKEN), demo.USER_ID),
        )
    yield connection
    connection.close()


@pytest.fixture
def client(app: FastAPI, db: sqlite3.Connection) -> Generator[TestClient]:
    """Signed in as the demo user."""
    with TestClient(app, headers={"Authorization": f"Bearer {TOKEN}"}) as test_client:
        yield test_client

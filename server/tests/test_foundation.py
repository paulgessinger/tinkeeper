import sqlite3

import pytest
from fastapi.testclient import TestClient
from pydantic import ValidationError

from tinkeeper.barcodes import normalise
from tinkeeper.config import Settings
from tinkeeper.db import migrate, transaction


def test_demo_data_is_consistent(db: sqlite3.Connection) -> None:
    wrong = db.execute(
        """SELECT l.id FROM lots l LEFT JOIN event_changes c ON c.lot_id = l.id
           GROUP BY l.id HAVING l.count <> total(c.delta)"""
    ).fetchall()
    assert wrong == []
    for row in db.execute("SELECT code FROM barcodes"):
        assert normalise(row["code"]) == row["code"]


def test_migrating_again_changes_nothing(db: sqlite3.Connection) -> None:
    migrate(db)
    assert db.execute("SELECT count(*) FROM locations").fetchone()[0] == 4


def test_transaction_rolls_back(db: sqlite3.Connection) -> None:
    with pytest.raises(RuntimeError), transaction(db):
        db.execute("UPDATE lots SET count = 0")
        raise RuntimeError
    assert db.execute("SELECT sum(count) FROM lots").fetchone()[0] == 27


def test_needs_a_session(client: TestClient) -> None:
    assert client.get("/api/v1/me").json()["name"] == "Demo"
    response = client.get("/api/v1/me", headers={"Authorization": "Bearer wrong"})
    assert response.status_code == 401
    assert response.json()["error"]["code"] == "not_signed_in"


def test_invalid_requests_use_the_error_format(client: TestClient) -> None:
    response = client.post("/api/v1/events", json={"type": "set"})
    assert response.status_code == 422
    assert response.json()["error"]["code"] == "invalid_request"


def test_development_login_excludes_oidc() -> None:
    with pytest.raises(ValidationError):
        Settings(dev_login=True, oidc_issuer="https://id.example.org")

import pytest
from fastapi.testclient import TestClient
from pydantic import ValidationError
from sqlalchemy import Connection, func, select, update

from tinkeeper.barcodes import normalise
from tinkeeper.config import Settings
from tinkeeper.db import transaction
from tinkeeper.schema import barcodes, event_changes, lots


def test_demo_data_is_consistent(db: Connection) -> None:
    wrong = db.execute(
        select(lots.c.id)
        .outerjoin_from(lots, event_changes)
        .group_by(lots.c.id)
        .having(lots.c.count != func.coalesce(func.sum(event_changes.c.delta), 0))
    ).all()
    assert wrong == []
    for code in db.scalars(select(barcodes.c.code)):
        assert normalise(code) == code


def test_transaction_rolls_back(db: Connection) -> None:
    with pytest.raises(RuntimeError), transaction(db):
        db.execute(update(lots).values(count=0))
        raise RuntimeError
    assert db.scalar(select(func.sum(lots.c.count))) == 27


def test_transactions_cannot_be_nested(db: Connection) -> None:
    with transaction(db):
        db.execute(update(lots).values(count=1))
        with pytest.raises(RuntimeError), transaction(db):
            pass
    assert db.scalar(select(func.max(lots.c.count))) == 1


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

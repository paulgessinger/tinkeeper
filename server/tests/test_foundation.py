from collections.abc import Generator
from concurrent.futures import ThreadPoolExecutor
from typing import Any
from uuid import uuid4

import pytest
from fastapi.testclient import TestClient
from pydantic import SecretStr, ValidationError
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


@pytest.mark.parametrize(
    "settings",
    [
        {"dev_login": True, "oidc_issuer": "https://id.example.org"},
        {"dev_login": True, "oidc_issuer": "", "oidc_client_id": "x"},
        {"oidc_issuer": "https://id.example.org", "oidc_client_id": "x"},
        {"oidc_issuer": "", "oidc_client_id": "x", "oidc_client_secret": "y"},
        {"oidc_issuer": "https://id.example.org", "oidc_client_id": "x", "oidc_client_secret": "y"},
    ],
)
def test_refuses_an_unclear_login(settings: dict[str, Any]) -> None:
    with pytest.raises(ValidationError):
        Settings(**settings)


def test_settings_hide_the_secret() -> None:
    settings = Settings(
        oidc_issuer="https://id.example.org",
        oidc_client_id="x",
        oidc_client_secret=SecretStr("hidden"),
        public_url="https://tinkeeper.example.org",
    )
    assert "hidden" not in repr(settings)


def test_more_requests_than_threads(client: TestClient) -> None:
    def get(_: int) -> int:
        return client.get("/api/v1/stock").status_code

    with ThreadPoolExecutor(150) as pool:
        assert set(pool.map(get, range(150))) == {200}


@pytest.mark.parametrize("with_length", [True, False])
def test_large_requests(client: TestClient, with_length: bool) -> None:
    def chunks() -> Generator[bytes]:
        for _ in range(20):
            yield b"x" * 100_000

    body = b"x" * 2_000_000 if with_length else chunks()
    response = client.post("/api/v1/events", content=body)
    assert response.status_code == 413
    assert response.json()["error"]["code"] == "invalid_request"


@pytest.mark.parametrize("name", ["\u0000", "\u200b", " ", "\u200d"])
def test_invisible_names(client: TestClient, name: str) -> None:
    response = client.post("/api/v1/locations", json={"id": str(uuid4()), "name": name})
    assert response.status_code == 422


def test_names_that_look_the_same(client: TestClient) -> None:
    for name, status in (("M\u00fcsli", 200), ("Mu\u0308sli", 409)):
        response = client.post("/api/v1/locations", json={"id": str(uuid4()), "name": name})
        assert response.status_code == status


@pytest.mark.parametrize("expires_on", [0, "0", "0001-01-01", "2027-02-30"])
def test_strange_dates(client: TestClient, expires_on: object) -> None:
    item = {"id": str(uuid4()), "code": "4000000002741", "scans": 1, "expires_on": expires_on}
    assert client.post("/api/v1/inbox", json=item).status_code == 422


@pytest.mark.parametrize(
    ("method", "path", "status", "code"),
    [("GET", "nothing", 404, "not_found"), ("DELETE", "stock", 405, "invalid_request")],
)
def test_all_api_errors_have_the_same_format(
    client: TestClient, method: str, path: str, status: int, code: str
) -> None:
    response = client.request(method, f"/api/v1/{path}")
    assert (response.status_code, response.json()["error"]["code"]) == (status, code)

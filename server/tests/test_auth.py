import hashlib
from base64 import urlsafe_b64encode
from collections.abc import Generator
from datetime import timedelta
from typing import Any
from urllib.parse import parse_qs, urlsplit

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient
from httpx2 import Response
from sqlalchemy import Connection, func, select, update

from tinkeeper.app import create_app
from tinkeeper.auth import hash_secret
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import transaction
from tinkeeper.schema import identities, login_codes, sessions, users

VERIFIER = "correct-horse-battery-staple-0123456789-abcdef"
CHALLENGE = urlsafe_b64encode(hashlib.sha256(VERIFIER.encode()).digest()).rstrip(b"=").decode()
APP = {"client": "app", "state": "s&t=a/t+e", "code_challenge": CHALLENGE}
SAME_SITE = {"Origin": "http://testserver"}


@pytest.fixture
def browser(app: FastAPI, db: Connection) -> Generator[TestClient]:
    with TestClient(app, follow_redirects=False) as client:
        yield client


def sign_in(
    browser: TestClient,
    name: str = "Ada",
    admin: bool = False,
    params: dict[str, str] | None = None,
) -> Response:
    data = {"name": name, "household": "Demo"} | ({"is_admin": "true"} if admin else {})
    return browser.post("/login", params=params, data=data, headers=SAME_SITE)


def app_code(browser: TestClient, name: str = "Ada", admin: bool = False) -> str:
    response = sign_in(browser, name, admin, APP)
    assert response.status_code == 303
    location = urlsplit(response.headers["location"])
    assert (location.scheme, location.netloc, location.path) == ("tinkeeper", "login", "")
    query = parse_qs(location.query)
    assert query["state"] == [APP["state"]]
    return query["code"][0]


def exchange(browser: TestClient, code: str, verifier: str = VERIFIER) -> Any:
    return browser.post("/api/v1/session", json={"code": code, "code_verifier": verifier})


def bearer(session: dict[str, Any]) -> dict[str, str]:
    return {"Authorization": f"Bearer {session['token']}"}


def test_app_login(browser: TestClient, db: Connection, settings: Settings) -> None:
    page = browser.get("/login", params=APP)
    assert page.status_code == 200
    assert "tinkeeper_session" not in browser.cookies
    code = app_code(browser, "Ada", admin=True)
    session = exchange(browser, code).json()
    assert (session["user"]["name"], session["user"]["is_admin"]) == ("Ada", True)
    assert browser.get("/api/v1/me", headers=bearer(session)).json() == session["user"]

    db.rollback()
    token_hash = hash_secret(session["token"])
    stored = db.execute(select(sessions).where(sessions.c.token_hash == token_hash)).one()
    assert (stored.kind, stored.expires_at - stored.created_at) == (
        "app",
        settings.app_session_lifetime,
    )

    signed_out = browser.delete("/api/v1/session", headers=bearer(session))
    assert signed_out.status_code == 204
    assert browser.get("/api/v1/me", headers=bearer(session)).status_code == 401


def assert_login_failed(response: Any) -> None:
    assert response.status_code == 400
    assert response.json()["error"] == {
        "code": "login_failed",
        "message": "Signing in did not work, please try again",
    }


def test_code_works_once(browser: TestClient) -> None:
    code = app_code(browser)
    assert exchange(browser, code).status_code == 200
    assert_login_failed(exchange(browser, code))
    assert_login_failed(exchange(browser, "made-up"))


def test_wrong_verifier_uses_up_the_code(browser: TestClient) -> None:
    code = app_code(browser)
    assert_login_failed(exchange(browser, code, "x" * 43))
    assert_login_failed(exchange(browser, code))


def test_code_expires(browser: TestClient, db: Connection) -> None:
    code = app_code(browser)
    db.rollback()
    expires_at = db.execute(select(login_codes.c.expires_at)).scalar_one()
    assert timedelta(seconds=55) < expires_at - now() <= timedelta(seconds=60)
    with transaction(db):
        db.execute(update(login_codes).values(expires_at=now()))
    assert_login_failed(exchange(browser, code))


def test_only_hashes_are_stored(browser: TestClient, db: Connection) -> None:
    code = app_code(browser)
    db.rollback()
    assert db.execute(select(login_codes.c.code_hash)).scalar_one() == hash_secret(code)
    token = exchange(browser, code).json()["token"]
    db.rollback()
    assert token not in db.scalars(select(sessions.c.token_hash)).all()


def test_signing_in_deletes_what_expired(browser: TestClient, db: Connection) -> None:
    app_code(browser)
    with transaction(db):
        db.execute(update(login_codes).values(expires_at=now() - timedelta(seconds=1)))
        db.execute(update(sessions).values(expires_at=now() - timedelta(seconds=1)))
    sign_in(browser)
    db.rollback()
    assert db.scalar(select(func.count()).select_from(login_codes)) == 0
    assert db.execute(select(sessions.c.kind)).scalars().all() == ["web"]


def test_same_name_is_the_same_user(browser: TestClient, db: Connection) -> None:
    first = exchange(browser, app_code(browser, "Zoë", admin=True)).json()["user"]
    second = exchange(browser, app_code(browser, " ZOË ")).json()["user"]
    assert second == {"id": first["id"], "name": "ZOË", "is_admin": False}
    db.rollback()
    subjects = db.scalars(select(identities.c.subject).where(identities.c.issuer == "dev")).all()
    assert {subject.split("/")[1] for subject in subjects} == {"demo", "zoë"}
    assert len(subjects) == 2
    assert db.scalar(select(func.count()).select_from(users)) == 2


def test_web_login(browser: TestClient, db: Connection) -> None:
    response = sign_in(browser, "<Ada>", admin=True)
    assert (response.status_code, response.headers["location"]) == (303, "/")
    cookie = response.headers["set-cookie"]
    for part in ("HttpOnly", "SameSite=lax", "Path=/", "Max-Age=43200"):
        assert part in cookie
    assert "Secure" not in cookie
    home = browser.get("/")
    assert "&lt;Ada&gt; (administrator)" in home.text

    # The API takes neither the cookie nor its token.
    assert browser.get("/api/v1/me").status_code == 401
    token = browser.cookies["tinkeeper_session"]
    assert browser.get("/api/v1/me", headers=bearer({"token": token})).status_code == 401

    assert browser.post("/logout", headers=SAME_SITE).headers["location"] == "/login"
    assert "tinkeeper_session" not in browser.cookies
    browser.cookies.set("tinkeeper_session", token)
    assert browser.get("/").headers["location"] == "/login"


def test_cookie_is_secure_over_https(app: FastAPI, db: Connection) -> None:
    with TestClient(app, base_url="https://testserver", follow_redirects=False) as browser:
        response = browser.post(
            "/login",
            data={"name": "Ada", "household": "Demo"},
            headers={"Origin": "https://testserver"},
        )
    assert "Secure" in response.headers["set-cookie"]


@pytest.mark.parametrize(
    "headers",
    [
        {},
        {"Origin": "null"},
        {"Origin": "https://evil.example"},
        {"Origin": "http://testserver", "Sec-Fetch-Site": "cross-site"},
        {"Origin": "http://testserver", "Sec-Fetch-Site": "same-site"},
    ],
)
def test_forms_from_other_sites(browser: TestClient, headers: dict[str, str]) -> None:
    for path in ("/login", "/logout"):
        response = browser.post(path, data={"name": "Ada", "household": "Demo"}, headers=headers)
        assert response.status_code == 403
        assert "set-cookie" not in response.headers


@pytest.mark.parametrize(
    "change",
    [
        {"client": "other"},
        {"state": ""},
        {"state": "x" * 513},
        {"state": "a\nb"},
        {"code_challenge": ""},
        {"code_challenge": CHALLENGE + "="},
        {"code_challenge": CHALLENGE[:-1] + "+"},
    ],
)
def test_invalid_app_parameters(browser: TestClient, change: dict[str, str]) -> None:
    params = APP | change
    assert browser.get("/login", params=params).status_code == 400
    response = sign_in(browser, params=params)
    assert response.status_code == 400
    assert "location" not in response.headers


@pytest.mark.parametrize("name", ["", "  ", "x" * 201])
def test_invalid_names(browser: TestClient, name: str) -> None:
    response = sign_in(browser, name)
    assert response.status_code == 422
    assert "Enter names" in response.text


def test_login_not_configured(settings: Settings) -> None:
    app = create_app(settings.model_copy(update={"dev_login": False}))
    with TestClient(app, follow_redirects=False) as browser:
        for response in (browser.get("/login"), sign_in(browser), sign_in(browser, params=APP)):
            assert response.status_code == 503
            assert "not configured" in response.text
            assert "set-cookie" not in response.headers
    app.state.engine.dispose()


def test_style_sheet(browser: TestClient) -> None:
    assert browser.get("/static/style.css").headers["content-type"].startswith("text/css")


def test_development_sessions_end_with_the_development_login(
    browser: TestClient, settings: Settings
) -> None:
    token = exchange(browser, app_code(browser, admin=True)).json()["token"]
    headers = {"Authorization": f"Bearer {token}"}
    assert browser.get("/api/v1/me", headers=headers).status_code == 200
    with TestClient(create_app(settings)) as restarted:
        assert restarted.get("/api/v1/me", headers=headers).status_code == 200
    without = settings.model_copy(update={"dev_login": False})
    with TestClient(create_app(without)) as restarted:
        assert restarted.get("/api/v1/me", headers=headers).status_code == 401


def test_strange_login_code(browser: TestClient) -> None:
    response = browser.post(
        "/api/v1/session",
        content=f'{{"code": "\\ud800", "code_verifier": "{VERIFIER}"}}',
        headers={"Content-Type": "application/json"},
    )
    assert response.status_code == 422

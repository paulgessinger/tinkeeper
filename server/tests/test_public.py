"""What protects a server that anyone can reach, backups, and deleting a household."""

import asyncio
import os
import re
import sqlite3
import time
from datetime import date, timedelta
from pathlib import Path
from typing import Any
from uuid import uuid4

import pytest
from authenticator import ORIGIN, SAME_SITE
from conftest import TODAY
from fastapi import FastAPI
from fastapi.testclient import TestClient
from sqlalchemy import Connection, func, insert, select
from starlette.types import Message, Receive, Scope, Send
from typer.testing import CliRunner

from tinkeeper import admin, auth, demo, schema
from tinkeeper.app import create_app
from tinkeeper.cli import app as cli
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import back_up_daily, open_database, transaction
from tinkeeper.demo import HOUSEHOLD_ID, USER_ID
from tinkeeper.limits import LimitBody
from tinkeeper.public import ATTEMPTS, ATTEMPTS_OF_A_SITE, MOST_ADDRESSES, Attempts
from tinkeeper.schema import users

LIMITED: list[tuple[str, str, Any]] = [
    ("POST", "/login/passkey", {}),
    ("POST", "/invite", {"token": "x"}),
    ("POST", "/invite/accept", {"token": "x"}),
    ("POST", "/api/v1/session", {"code": "x", "code_verifier": "x" * 43}),
]


@pytest.fixture
def public(tmp_path: Path) -> FastAPI:
    return create_app(Settings(data_dir=tmp_path, public_url=ORIGIN))


# Host names and headers


@pytest.mark.parametrize(
    ("host", "status"),
    [
        ("tinkeeper.example.org", 200),
        ("Tinkeeper.Example.org:443", 200),
        ("tinkeeper.example.org:8377", 421),
        ("evil.example", 421),
        ("192.0.2.1", 421),
        ("tinkeeper.example.org.evil.example", 421),
        ("", 421),
    ],
)
def test_host_names(public: FastAPI, host: str, status: int) -> None:
    with TestClient(public, base_url=ORIGIN) as browser:
        response = browser.get("/login", headers={"Host": host})
        assert response.status_code == status
        # From inside the container
        assert browser.get("/healthz", headers={"Host": "127.0.0.1:8377"}).status_code == 200


def test_headers(public: FastAPI, client: TestClient) -> None:
    with TestClient(public, base_url=ORIGIN) as browser:
        for path in ("/login", "/api/v1/me", "/static/style.css", "/nothing", "/healthz"):
            headers = browser.get(path).headers
            assert headers["strict-transport-security"] == "max-age=31536000"
            assert headers["referrer-policy"] == "same-origin"
            assert headers["x-content-type-options"] == "nosniff"
    # Not during development, or the browser would insist on HTTPS there from then on.
    assert "strict-transport-security" not in client.get("/login").headers


def test_other_servers_of_the_host_may_use_http(tmp_path: Path) -> None:
    address = f"{ORIGIN}:8444"
    app = create_app(Settings(data_dir=tmp_path, public_url=address))
    with TestClient(app, base_url=address) as browser:
        response = browser.get("/login")
        assert response.status_code == 200
        assert "strict-transport-security" not in response.headers


def test_no_description_of_the_api(client: TestClient) -> None:
    for path in ("/docs", "/redoc", "/openapi.json"):
        assert client.get(path).status_code == 404


# Limits


@pytest.mark.parametrize(("method", "path", "body"), LIMITED)
def test_attempts_are_limited(public: FastAPI, method: str, path: str, body: Any) -> None:
    kind = "json" if path.startswith("/api/") else "data"
    with TestClient(public, base_url=ORIGIN, headers=SAME_SITE, follow_redirects=False) as browser:
        for _ in range(ATTEMPTS):
            assert browser.request(method, path, **{kind: body}).status_code != 429
        response = browser.request(method, path, **{kind: body})
        assert response.status_code == 429
        assert response.headers["retry-after"] == "60"
        assert "Too many attempts" in response.text
        # Together, not each of them
        assert browser.post("/invite", data={"token": "x"}).status_code == 429
        # Those who are signed in do not notice.
        assert browser.get("/login").status_code == 200


def test_all_routes_without_a_session_are_known(app: FastAPI, db: Connection) -> None:
    """A new one needs a limit, or a reason why it does not."""
    harmless = {"/login", "/logout", "/invite", "/healthz"}
    limited = {(method, path) for method, path, _ in LIMITED}
    with TestClient(app, headers=SAME_SITE, follow_redirects=False) as stranger:
        for route in _routes(app):
            path = re.sub(r"\{[^}]*\}", str(uuid4()), route.path)
            for method in (route.methods or set[str]()) - {"HEAD"}:
                if (method, route.path) in limited or route.path in harmless | _icons():
                    continue
                response = stranger.request(method, path)
                is_refused = (
                    response.status_code == 401 or response.headers.get("location") == "/login"
                )
                assert is_refused, (method, route.path)


def _routes(app: FastAPI) -> list[Any]:
    from fastapi.routing import APIRoute

    from tinkeeper.routes import account, api, server, signin, web

    routes = [r for part in (account, api, server, signin, web) for r in part.router.routes]
    return [route for route in routes if isinstance(route, APIRoute)]


def _icons() -> set[str]:
    from tinkeeper.routes.web import ICON_TYPES

    return {f"/{name}" for name in ICON_TYPES}


def test_counting() -> None:
    current = 0.0
    attempts = Attempts(lambda: current)

    def use(address: str) -> int:
        return sum(attempts.is_allowed(address) for _ in range(ATTEMPTS + 5))

    assert use("192.0.2.1") == ATTEMPTS
    assert use("::ffff:192.0.2.1") == 0
    assert use("192.0.2.2") == ATTEMPTS
    assert use("2001:db8::1") == ATTEMPTS
    assert use("2001:db8::ffff:2") == 0
    assert use("2001:db8:0:1::1") == ATTEMPTS
    current = 60
    assert use("192.0.2.1") == ATTEMPTS


def test_many_addresses_do_not_fill_the_memory() -> None:
    attempts = Attempts(lambda: 0.0)
    for number in range(MOST_ADDRESSES + 1000):
        attempts.is_allowed(f"10.{number >> 16}.{number >> 8 & 255}.{number & 255}")
    assert len(attempts._counts) == MOST_ADDRESSES  # pyright: ignore[reportPrivateUsage]
    # The others are not locked out by this.
    assert all(attempts.is_allowed("192.0.2.1") for _ in range(ATTEMPTS + 5))


def test_one_site_cannot_use_up_the_memory() -> None:
    attempts = Attempts(lambda: 0.0)
    allowed = sum(attempts.is_allowed(f"2001:db8:0:{number:x}::1") for number in range(5000))
    assert allowed == ATTEMPTS_OF_A_SITE
    assert len(attempts._counts) == ATTEMPTS_OF_A_SITE + 1  # pyright: ignore[reportPrivateUsage]
    assert attempts.is_allowed("2001:db8:1::1")


# Requests that would take a lot of memory


def test_many_mistakes_give_a_short_answer(client: TestClient) -> None:
    body = {f"k{number}": 0 for number in range(2500)}
    response = client.post("/api/v1/session", json=body)
    assert response.status_code == 422
    assert len(response.content) < 2000


def test_body_that_never_ends() -> None:
    async def app(scope: Scope, receive: Receive, send: Send) -> None:
        while (await receive()).get("more_body"):
            pass
        raise AssertionError("The body is not complete")

    async def run() -> list[Message]:
        waiting = [{"type": "http.request", "body": b"x", "more_body": True}]
        sent: list[Message] = []

        async def receive() -> Message:
            if waiting:
                return waiting.pop()
            await asyncio.sleep(60)
            raise AssertionError

        async def send(message: Message) -> None:
            sent.append(message)

        await LimitBody(app, limit=100, seconds=0.05)(
            {"type": "http", "path": "/api/v1/events", "headers": []}, receive, send
        )
        return sent

    start, _ = asyncio.run(run())
    assert start["status"] == 408


def test_bodies_that_are_not_finished() -> None:
    """One customer cannot use up all requests that the server takes at the same time."""
    served = 0

    async def app(scope: Scope, receive: Receive, send: Send) -> None:
        nonlocal served
        while (await receive()).get("more_body"):
            pass
        served += 1

    async def run() -> None:
        limited = LimitBody(app, limit=100, seconds=60)
        release = asyncio.Event()

        async def ask(address: str, has_body: bool = True) -> list[Message]:
            sent: list[Message] = []

            async def receive() -> Message:
                if has_body:
                    await release.wait()
                return {"type": "http.request", "body": b""}

            async def send(message: Message) -> None:
                sent.append(message)

            headers = [(b"content-length", b"5")] if has_body else []
            scope = {"type": "http", "path": "/api/v1/events", "headers": headers}
            scope = {**scope, "client": (address, 1)}
            await limited(scope, receive, send)
            return sent

        # Of the same customer, who has a whole network of addresses
        held = [asyncio.create_task(ask(f"2001:db8::{number}")) for number in range(10)]
        await asyncio.sleep(0)
        refused, _ = await ask("2001:db8::ffff")
        assert refused["status"] == 429
        assert await ask("2001:db8::ffff", has_body=False) == []
        other = asyncio.create_task(ask("192.0.2.1"))
        release.set()
        await asyncio.gather(*held, other)
        assert await ask("2001:db8::ffff") == []

    asyncio.run(run())
    assert served == 13


def test_development_login_is_not_for_the_network() -> None:
    env = {"TINKEEPER_DEV_LOGIN": "true"}
    result = CliRunner().invoke(cli, ["serve", "--host", "0.0.0.0"], env=env)
    assert result.exit_code == 1
    assert "only works with --host 127.0.0.1" in result.stderr


# Backups


def test_backup_and_restore(db: Connection, settings: Settings, tmp_path: Path) -> None:
    result = CliRunner().invoke(cli, ["backup"], env={"TINKEEPER_DATA_DIR": str(settings.data_dir)})
    assert result.exit_code == 0, result.output
    folder = settings.data_dir / "backups"
    path = folder / f"tinkeeper-{date.today().isoformat()}.sqlite3"
    assert result.stdout.strip() == str(path)
    assert list(folder.iterdir()) == [path]

    # As the README says: put it in place of the database.
    restored = Settings(data_dir=tmp_path / "restored", dev_login=True)
    restored.data_dir.mkdir()
    path.replace(restored.database_path)
    app = create_app(restored)
    token = {"Authorization": "Bearer app-token-of-the-demo-user"}
    with TestClient(app, headers=token) as client:
        assert len(client.get("/api/v1/stock").json()["parents"]) == 11
    app.state.engine.dispose()


def test_old_backups_are_deleted(db: Connection, settings: Settings, tmp_path: Path) -> None:
    folder = tmp_path / "elsewhere"
    folder.mkdir()
    ages = {
        "tinkeeper-2026-12-01.sqlite3": 21,
        "tinkeeper-2026-12-10.sqlite3": 12,
        "tinkeeper-schema-households_0001.sqlite3": 100,
        "holiday.sqlite3": 100,
    }
    for name, days in ages.items():
        (folder / name).touch()
        then = time.time() - timedelta(days=days).total_seconds()
        os.utime(folder / name, (then, then))
    new = back_up_daily(settings.database_path, folder, TODAY, timedelta(days=14))
    assert {file.name for file in folder.iterdir()} == {
        new.name,
        "tinkeeper-2026-12-10.sqlite3",
        "holiday.sqlite3",
    }


def test_deleted_data_is_overwritten(db: Connection, settings: Settings) -> None:
    db.commit()
    assert db.exec_driver_sql("PRAGMA secure_delete").scalar() == 1
    admin.delete_household(db, HOUSEHOLD_ID)
    path = back_up_daily(settings.database_path, settings.data_dir, TODAY, timedelta(days=14))
    assert b"Canned tomatoes" not in path.read_bytes()


def test_failed_backup_deletes_nothing(tmp_path: Path) -> None:
    broken = tmp_path / "tinkeeper.sqlite3"
    broken.write_bytes(b"not a database" * 100)
    old = tmp_path / "backups" / "tinkeeper-2020-01-01.sqlite3"
    old.parent.mkdir()
    old.touch()
    os.utime(old, (0, 0))
    with pytest.raises(sqlite3.DatabaseError):
        back_up_daily(broken, old.parent, TODAY, timedelta(days=14))
    assert old.exists()


def test_backup_without_a_database(tmp_path: Path) -> None:
    result = CliRunner().invoke(cli, ["backup"], env={"TINKEEPER_DATA_DIR": str(tmp_path)})
    assert result.exit_code == 1
    assert not list(tmp_path.iterdir())


# Deleting a household


@pytest.fixture
def owner(app: FastAPI, db: Connection, settings: Settings) -> TestClient:
    """The administrator of the server, in another household than the demo one."""
    user_id = auth.dev_user(db, "Olga", "Home", is_admin=True, is_server_admin=True)
    token = auth.start_web_session(db, user_id, settings.web_session_lifetime)
    browser = TestClient(app, headers=SAME_SITE, follow_redirects=False)
    browser.cookies.set(auth.SESSION_COOKIE, token)
    return browser


def rows(db: Connection) -> dict[str, int]:
    db.rollback()
    return {
        table.name: db.scalar(select(func.count()).select_from(table)) or 0
        for table in schema.metadata.sorted_tables
    }


def test_delete_household(
    owner: TestClient, client: TestClient, db: Connection, settings: Settings
) -> None:
    before = rows(db)
    twin, twin_user = uuid4(), uuid4()
    with transaction(db):
        demo.fill(db, TODAY, twin, twin_user)
        for kind, household_id, user_id in (
            ("household", None, None),
            ("join", twin, None),
            ("recovery", twin, twin_user),
        ):
            db.execute(
                insert(schema.invites).values(
                    id=uuid4(),
                    token_hash=kind,
                    kind=kind,
                    household_id=household_id,
                    user_id=user_id,
                    created_by=twin_user,
                    created_at=now(),
                    expires_at=now() + timedelta(days=1),
                )
            )
        db.execute(
            insert(schema.passkeys).values(
                id=uuid4(),
                credential_id=b"x",
                user_id=twin_user,
                public_key=b"x",
                sign_count=0,
                name="x",
                created_at=now(),
            )
        )
        auth.create_session(db, twin_user, "app", timedelta(days=1))
    auth.start_app_login(db, twin_user, "x" * 43)
    path = f"/server/households/{twin}/delete"

    wrong = owner.post(path, data={"name": "Dem"})
    assert wrong.status_code == 422 and "not the name" in wrong.text
    assert rows(db) != before
    response = owner.post(path, data={"name": " Demo "})
    assert response.headers["location"] == "/server?done=household-deleted"
    assert rows(db) == before
    assert client.get("/api/v1/stock").status_code == 200
    assert owner.post(path, data={"name": "Demo"}).status_code == 404


def test_own_household_stays(owner: TestClient, db: Connection) -> None:
    home = db.scalar(select(users.c.household_id).where(users.c.name == "Olga"))
    response = owner.post(f"/server/households/{home}/delete", data={"name": "Home"})
    assert response.status_code == 422
    assert "your own household" in response.text


def test_household_of_another_administrator_of_the_server(
    owner: TestClient, db: Connection
) -> None:
    auth.dev_user(db, "Ada", "Demo", is_admin=False, is_server_admin=True)
    before = rows(db)
    response = owner.post(f"/server/households/{HOUSEHOLD_ID}/delete", data={"name": "Demo"})
    assert response.status_code == 422
    assert "An administrator of the server lives here" in response.text
    assert rows(db) == before


def test_deleting_needs_the_administrator_of_the_server(
    app: FastAPI, db: Connection, settings: Settings
) -> None:
    token = auth.start_web_session(db, USER_ID, settings.web_session_lifetime)
    browser = TestClient(app, headers=SAME_SITE, follow_redirects=False)
    browser.cookies.set(auth.SESSION_COOKIE, token)
    path = f"/server/households/{HOUSEHOLD_ID}/delete"
    assert browser.post(path, data={"name": "Demo"}).status_code == 403


def test_delete_in_the_right_order(db: Connection, settings: Settings) -> None:
    """The household with everything in it, straight from the function."""
    admin.delete_household(db, HOUSEHOLD_ID)
    engine = open_database(settings.database_path)
    with engine.connect() as fresh:
        assert set(rows(fresh).values()) == {0}
    engine.dispose()

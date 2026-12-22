"""The settings page, which only administrators may see and use."""

import re
from collections.abc import Generator
from uuid import UUID, uuid4

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient
from httpx2 import Response
from sqlalchemy import Connection, func, insert, select, update

from tinkeeper import auth, schema
from tinkeeper.clock import now
from tinkeeper.db import transaction
from tinkeeper.demo import CELLAR, FREEZER, HOUSEHOLD_ID, PANTRY, USER_ID

FRIDGE = UUID("7b0f0c5e-0c52-4a53-9d5b-3a6f2f8f1a04")
SAME_SITE = {"Origin": "http://testserver"}
FORMS: list[tuple[str, dict[str, str]]] = [
    ("/settings/locations", {"name": "Attic"}),
    (f"/settings/locations/{FRIDGE}", {"name": "Attic"}),
    (f"/settings/locations/{FRIDGE}/delete", {}),
    (f"/settings/users/{USER_ID}/end-sessions", {}),
    ("/settings/name", {"name": "Mine"}),
    ("/settings/invites", {}),
    (f"/settings/users/{USER_ID}/role", {"is_admin": "true"}),
    (f"/settings/users/{USER_ID}/remove", {}),
    (f"/settings/users/{USER_ID}/recover", {}),
]


def sign_in(client: TestClient, name: str, is_admin: bool, is_server_admin: bool = False) -> None:
    data = {"name": name, "household": "Demo"} | ({"is_admin": "true"} if is_admin else {})
    data |= {"is_server_admin": "true"} if is_server_admin else {}
    assert client.post("/login", data=data, headers=SAME_SITE).status_code == 303


@pytest.fixture
def stranger(app: FastAPI, db: Connection) -> Generator[TestClient]:
    with TestClient(app, headers=SAME_SITE, follow_redirects=False) as client:
        yield client


@pytest.fixture
def admin(app: FastAPI, db: Connection) -> Generator[TestClient]:
    with TestClient(app, headers=SAME_SITE, follow_redirects=False) as client:
        sign_in(client, "Ada", is_admin=True)
        yield client


def location_names(db: Connection) -> list[str]:
    db.rollback()
    return sorted(db.scalars(select(schema.locations.c.name)))


def assert_unchanged(db: Connection) -> None:
    assert location_names(db) == ["Cellar", "Freezer", "Fridge", "Pantry"]
    demo_sessions = schema.sessions.c.user_id == USER_ID
    assert db.scalar(select(func.count()).select_from(schema.sessions).where(demo_sessions)) == 1


def assert_done(admin: TestClient, response: Response, message: str) -> None:
    assert response.status_code == 303
    assert message in admin.get(response.headers["location"]).text


# Access


@pytest.mark.parametrize(("path", "data"), FORMS)
def test_forms_need_an_administrator(
    stranger: TestClient, client: TestClient, db: Connection, path: str, data: dict[str, str]
) -> None:
    signed_out = stranger.post(path, data=data)
    assert (signed_out.status_code, signed_out.headers["location"]) == (303, "/login")

    sign_in(stranger, "Bob", is_admin=False)
    regular = stranger.post(path, data=data)
    assert regular.status_code == 403
    assert "Only administrators can do this" in regular.text

    # Not even if the user of the app is an administrator.
    with transaction(db):
        db.execute(update(schema.users).values(is_admin=True).where(schema.users.c.id == USER_ID))
    app_token = client.post(path, data=data, headers=SAME_SITE, follow_redirects=False)
    assert (app_token.status_code, app_token.headers["location"]) == (303, "/login")
    assert_unchanged(db)


@pytest.mark.parametrize(("path", "data"), FORMS)
@pytest.mark.parametrize(
    "headers",
    [{"Origin": "https://evil.example"}, {"Origin": "null"}, {"Sec-Fetch-Site": "cross-site"}],
)
def test_forms_from_other_sites(
    admin: TestClient, db: Connection, path: str, data: dict[str, str], headers: dict[str, str]
) -> None:
    response = admin.post(path, data=data, headers=headers)
    assert response.status_code == 403
    assert "sent by another site" in response.text
    assert_unchanged(db)


def test_page_needs_an_administrator(stranger: TestClient, admin: TestClient) -> None:
    sign_in(stranger, "Bob", is_admin=False)
    refused = stranger.get("/settings")
    assert refused.status_code == 403
    assert refused.headers["content-type"].startswith("text/html")
    assert "Only administrators can do this" in refused.text
    assert 'href="/settings"' in admin.get("/").text
    page = admin.get("/settings")
    assert page.status_code == 200
    assert " style=" not in page.text


def test_losing_the_rights_takes_effect(admin: TestClient) -> None:
    assert admin.get("/settings").status_code == 200
    sign_in(admin, "Ada", is_admin=False)
    assert admin.get("/settings").status_code == 403


# Locations


def test_add_location(admin: TestClient, db: Connection) -> None:
    response = admin.post("/settings/locations", data={"name": "  Attic <b>"})
    assert_done(admin, response, "The location was added.")
    assert "Attic <b>" in location_names(db)
    page = admin.get("/settings").text
    assert 'value="Attic &lt;b&gt;"' in page
    assert "<b>" not in page


@pytest.mark.parametrize("path", ["/settings/locations", f"/settings/locations/{FRIDGE}"])
@pytest.mark.parametrize(
    ("name", "status", "message"),
    [
        ("pANTRY", 409, "“pANTRY” exists already"),
        ("  ", 422, "Enter a name"),
        ("x" * 201, 422, "Enter a name"),
        ('"><script>', 409, "exists already"),
    ],
)
def test_wrong_names(
    admin: TestClient, db: Connection, path: str, name: str, status: int, message: str
) -> None:
    if "script" in name:
        admin.post("/settings/locations", data={"name": name})
    before = location_names(db)
    response = admin.post(path, data={"name": name})
    assert response.status_code == status
    assert message in response.text
    assert "<script" not in response.text
    # What was typed can be corrected.
    typed = re.findall(r'value="([^"]*)"[^>]*aria-invalid', response.text)
    assert typed == [name.replace('"><script>', "&#34;&gt;&lt;script&gt;")]
    assert location_names(db) == before


def test_missing_name(admin: TestClient) -> None:
    assert admin.post("/settings/locations").status_code == 422


def test_rename_location(admin: TestClient, db: Connection) -> None:
    response = admin.post(f"/settings/locations/{PANTRY}", data={"name": "Larder"})
    assert_done(admin, response, "The location was renamed.")
    assert location_names(db) == ["Cellar", "Freezer", "Fridge", "Larder"]
    assert "Larder" in admin.get("/").text
    # Only the case, which is no conflict with itself.
    assert admin.post(f"/settings/locations/{PANTRY}", data={"name": "LARDER"}).status_code == 303
    assert "LARDER" in location_names(db)
    # The old name is free again.
    assert admin.post("/settings/locations", data={"name": "pantry"}).status_code == 303


def test_delete_location(admin: TestClient, db: Connection) -> None:
    page = admin.get("/settings").text
    assert f"/settings/locations/{FRIDGE}/delete" in page
    assert f"/settings/locations/{PANTRY}/delete" not in page
    response = admin.post(f"/settings/locations/{FRIDGE}/delete")
    assert_done(admin, response, "The location was deleted.")
    assert location_names(db) == ["Cellar", "Freezer", "Pantry"]


def test_delete_location_with_stock(admin: TestClient, db: Connection) -> None:
    response = admin.post(f"/settings/locations/{CELLAR}/delete")
    assert response.status_code == 409
    assert "“Cellar” cannot be deleted: 9 items here, default of 1 parent product" in response.text
    assert_unchanged(db)


def test_delete_location_of_the_past(admin: TestClient, db: Connection) -> None:
    """Empty lots stay, because history and undo refer to them."""
    with transaction(db):
        db.execute(update(schema.parents).values(default_location_id=PANTRY))
        db.execute(update(schema.lots).where(schema.lots.c.location_id == FREEZER).values(count=0))
    response = admin.post(f"/settings/locations/{FREEZER}/delete")
    assert response.status_code == 409
    assert "“Freezer” cannot be deleted: part of the history" in response.text
    assert_unchanged(db)


def test_delete_location_of_the_inbox(admin: TestClient, db: Connection) -> None:
    with transaction(db):
        db.execute(
            insert(schema.inbox).values(
                household_id=HOUSEHOLD_ID,
                id=uuid4(),
                code="4000000000990",
                scans=1,
                location_id=FRIDGE,
                user_id=USER_ID,
                created_at=now(),
            )
        )
    assert admin.post(f"/settings/locations/{FRIDGE}/delete").status_code == 409
    assert_unchanged(db)


def test_unknown_ids(admin: TestClient) -> None:
    for path, data in (
        (f"/settings/locations/{uuid4()}", {"name": "Attic"}),
        (f"/settings/locations/{uuid4()}/delete", {}),
        (f"/settings/users/{uuid4()}/end-sessions", {}),
        ("/settings/locations/x/delete", {}),
    ):
        response = admin.post(path, data=data)
        assert response.status_code == 404
        assert "does not exist" in response.text


def test_messages_cannot_be_made_up(admin: TestClient) -> None:
    page = admin.get("/settings", params={"done": "Call this number"}).text
    assert "Call this number" not in page
    assert 'role="status"' not in page


# Users


def user_row(page: str, name: str) -> str:
    (row,) = (r for r in re.findall(r"<li>.*?</li>", page, re.DOTALL) if f'"name">{name}<' in r)
    return row


def test_users(admin: TestClient) -> None:
    page = admin.get("/settings").text
    ada, demo = user_row(page, "Ada"), user_row(page, "Demo")
    assert "Administrator" in ada and "on the web" in ada and "Last sign-in <time" in ada
    assert "Administrator" not in demo and "in the app" in demo
    assert "The development login is on" in page


def test_end_sessions(
    admin: TestClient, stranger: TestClient, client: TestClient, db: Connection
) -> None:
    sign_in(stranger, "Bob", is_admin=False)
    with transaction(db):
        db.execute(
            insert(schema.login_codes).values(
                code_hash=auth.hash_secret("code"),
                user_id=USER_ID,
                code_challenge="x",
                expires_at=now(),
            )
        )
    response = admin.post(f"/settings/users/{USER_ID}/end-sessions")
    assert_done(admin, response, "All sessions of this user were ended.")
    assert client.get("/api/v1/me").status_code == 401
    assert stranger.get("/").status_code == 200
    db.rollback()
    assert db.scalar(select(func.count()).select_from(schema.login_codes)) == 0
    row = user_row(admin.get("/settings").text, "Demo")
    assert "Last sign-in not known" in row and "End all sessions" not in row


def test_ending_ones_own_sessions(admin: TestClient, db: Connection) -> None:
    ada = db.scalar(select(schema.users.c.id).where(schema.users.c.name == "Ada"))
    response = admin.post(f"/settings/users/{ada}/end-sessions")
    assert response.status_code == 303
    assert admin.get(response.headers["location"]).headers["location"] == "/login"


# The server


def test_server_page_needs_its_administrator(stranger: TestClient, admin: TestClient) -> None:
    # Being one of the household is not enough.
    assert admin.get("/server").status_code == 403
    assert admin.post("/server/open-food-facts/update").status_code == 403
    assert 'href="/server"' not in admin.get("/").text
    sign_in(stranger, "Bob", is_admin=False, is_server_admin=True)
    assert stranger.get("/server").status_code == 200
    assert 'href="/server"' in stranger.get("/").text
    # And the other way around.
    assert stranger.get("/settings").status_code == 403
    forged = stranger.post("/server/open-food-facts/update", headers={"Origin": "null"})
    assert forged.status_code == 403


def test_open_food_facts(admin: TestClient) -> None:
    sign_in(admin, "Ada", is_admin=True, is_server_admin=True)
    page = admin.get("/server").text
    assert "local copy is switched off" in page
    assert "0 records" in page
    assert "Import now" not in page

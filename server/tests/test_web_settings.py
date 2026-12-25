"""The settings page. The locations are for everyone, and the rest only for administrators."""

import re
from collections.abc import Generator
from uuid import UUID, uuid4

import pytest
from conftest import scripts
from fastapi import FastAPI
from fastapi.routing import APIRoute
from fastapi.testclient import TestClient
from httpx2 import Response
from sqlalchemy import Connection, func, insert, select, update

from tinkeeper import auth, schema
from tinkeeper.clock import now
from tinkeeper.db import transaction
from tinkeeper.demo import CELLAR, FREEZER, HOUSEHOLD_ID, PANTRY, USER_ID
from tinkeeper.routes import web

FRIDGE = UUID("7b0f0c5e-0c52-4a53-9d5b-3a6f2f8f1a04")
SAME_SITE = {"Origin": "http://testserver"}
FOR_EVERYONE: list[tuple[str, dict[str, str]]] = [
    ("/settings/locations", {"name": "Attic"}),
    (f"/settings/locations/{FRIDGE}", {"name": "Attic"}),
    (f"/settings/locations/{FRIDGE}/delete", {}),
]
FOR_ADMINISTRATORS: list[tuple[str, dict[str, str]]] = [
    (f"/settings/users/{USER_ID}/end-sessions", {}),
    ("/settings/name", {"name": "Mine"}),
    ("/settings/import", {}),
    ("/settings/invites", {}),
    (f"/settings/users/{USER_ID}/role", {"is_admin": "true"}),
    (f"/settings/users/{USER_ID}/remove", {}),
    (f"/settings/users/{USER_ID}/recover", {}),
    (f"/settings/invites/{uuid4()}/delete", {}),
]


def sign_in(
    client: TestClient,
    name: str,
    is_admin: bool,
    is_server_admin: bool = False,
    household: str = "Demo",
) -> None:
    data = {"name": name, "household": household} | ({"is_admin": "true"} if is_admin else {})
    data |= {"is_server_admin": "true"} if is_server_admin else {}
    assert client.post("/login", data=data, headers=SAME_SITE).status_code == 303


@pytest.fixture
def stranger(app: FastAPI, db: Connection) -> Generator[TestClient]:
    with TestClient(app, headers=SAME_SITE, follow_redirects=False) as client:
        yield client


@pytest.fixture
def member(app: FastAPI, db: Connection) -> Generator[TestClient]:
    with TestClient(app, headers=SAME_SITE, follow_redirects=False) as client:
        sign_in(client, "Mia", is_admin=False)
        yield client


@pytest.fixture(params=["admin", "member"])
def anyone(request: pytest.FixtureRequest) -> TestClient:
    """Everybody in the household can change the locations."""
    return request.getfixturevalue(request.param)


@pytest.fixture
def admin(app: FastAPI, db: Connection) -> Generator[TestClient]:
    with TestClient(app, headers=SAME_SITE, follow_redirects=False) as client:
        sign_in(client, "Ada", is_admin=True)
        yield client


def headings(page: str) -> list[str]:
    return re.findall(r"<h2[^>]*>(.*?)</h2>", page)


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


@pytest.mark.parametrize(("path", "data"), FOR_EVERYONE + FOR_ADMINISTRATORS)
def test_forms_need_a_web_session(
    stranger: TestClient, client: TestClient, db: Connection, path: str, data: dict[str, str]
) -> None:
    signed_out = stranger.post(path, data=data)
    assert (signed_out.status_code, signed_out.headers["location"]) == (303, "/login")
    # The one of the app does not count, not even if its user is an administrator.
    with transaction(db):
        db.execute(update(schema.users).values(is_admin=True).where(schema.users.c.id == USER_ID))
    app_token = client.post(path, data=data, headers=SAME_SITE, follow_redirects=False)
    assert (app_token.status_code, app_token.headers["location"]) == (303, "/login")
    assert_unchanged(db)


@pytest.mark.parametrize(("path", "data"), FOR_ADMINISTRATORS)
def test_forms_need_an_administrator(
    member: TestClient, db: Connection, path: str, data: dict[str, str]
) -> None:
    refused = member.post(path, data=data)
    assert refused.status_code == 403
    assert "Only administrators can do this" in refused.text
    assert_unchanged(db)


def test_every_form_is_tested() -> None:
    """So that a new one is only for everyone if somebody has decided that."""
    paths = {
        route.path
        for route in web.router.routes
        if isinstance(route, APIRoute) and "POST" in (route.methods or ())
    }
    known = {re.sub(r"\{\w+\}", "{}", path) for path in paths if path.startswith("/settings/")}
    tested = [path for path, _ in FOR_EVERYONE + FOR_ADMINISTRATORS]
    assert known == {re.sub(r"[0-9a-f-]{36}", "{}", path) for path in tested}


@pytest.mark.parametrize(("path", "data"), FOR_EVERYONE + FOR_ADMINISTRATORS)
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


def test_page_of_an_administrator(admin: TestClient) -> None:
    page = admin.get("/settings")
    assert page.status_code == 200
    assert " style=" not in page.text
    assert headings(page.text) == [
        "Household",
        "Locations",
        "Export and import",
        "Members",
        "Invites",
    ]


def test_page_of_a_member(member: TestClient, admin: TestClient, db: Connection) -> None:
    """Nothing on it is only for administrators, also not when something went wrong."""
    assert 'href="/settings"' in member.get("/").text
    page = member.get("/settings")
    assert page.status_code == 200
    wrong = member.post("/settings/locations", data={"name": "Pantry"})
    assert wrong.status_code == 409
    for text in (page.text, wrong.text):
        assert headings(text) == ["Locations", "Export"]
        forms = set(re.findall(r'action="([^"]*)"', text))
        assert forms and all(
            form == "/logout" or form.startswith("/settings/locations") for form in forms
        )
        assert re.findall(r'href="/settings/[^"]*"', text) == ['href="/settings/export"']
        assert "Ada" not in text and "development login" not in text
    assert member.get(f"/settings/users/{USER_ID}/remove").status_code == 403


def test_losing_the_rights_takes_effect(admin: TestClient) -> None:
    assert "Members" in headings(admin.get("/settings").text)
    sign_in(admin, "Ada", is_admin=False)
    assert headings(admin.get("/settings").text) == ["Locations", "Export"]
    assert admin.post("/settings/name", data={"name": "Mine"}).status_code == 403


# Locations


def test_add_location(anyone: TestClient, db: Connection) -> None:
    response = anyone.post("/settings/locations", data={"name": "  Attic <b>"})
    assert_done(anyone, response, "The location was added.")
    assert "Attic <b>" in location_names(db)
    page = anyone.get("/settings").text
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
    anyone: TestClient, db: Connection, path: str, name: str, status: int, message: str
) -> None:
    if "script" in name:
        anyone.post("/settings/locations", data={"name": name})
    before = location_names(db)
    response = anyone.post(path, data={"name": name})
    assert response.status_code == status
    assert message in response.text
    assert scripts(response.text) == ["app.js"]
    # What was typed can be corrected.
    typed = re.findall(r'value="([^"]*)"[^>]*aria-invalid', response.text)
    assert typed == [name.replace('"><script>', "&#34;&gt;&lt;script&gt;")]
    assert location_names(db) == before


def test_missing_name(anyone: TestClient) -> None:
    assert anyone.post("/settings/locations").status_code == 422


def test_rename_location(anyone: TestClient, db: Connection) -> None:
    response = anyone.post(f"/settings/locations/{PANTRY}", data={"name": "Larder"})
    assert_done(anyone, response, "The location was renamed.")
    assert location_names(db) == ["Cellar", "Freezer", "Fridge", "Larder"]
    assert "Larder" in anyone.get("/").text
    # Only the case, which is no conflict with itself.
    assert anyone.post(f"/settings/locations/{PANTRY}", data={"name": "LARDER"}).status_code == 303
    assert "LARDER" in location_names(db)
    # The old name is free again.
    assert anyone.post("/settings/locations", data={"name": "pantry"}).status_code == 303


def test_delete_location(anyone: TestClient, db: Connection) -> None:
    page = anyone.get("/settings").text
    assert f"/settings/locations/{FRIDGE}/delete" in page
    assert f"/settings/locations/{PANTRY}/delete" not in page
    response = anyone.post(f"/settings/locations/{FRIDGE}/delete")
    assert_done(anyone, response, "The location was deleted.")
    assert location_names(db) == ["Cellar", "Freezer", "Pantry"]


def test_delete_location_with_stock(anyone: TestClient, db: Connection) -> None:
    response = anyone.post(f"/settings/locations/{CELLAR}/delete")
    assert response.status_code == 409
    assert "“Cellar” cannot be deleted: 9 items here, default of 1 parent product" in response.text
    assert_unchanged(db)


def test_delete_location_of_the_past(anyone: TestClient, db: Connection) -> None:
    """Empty lots stay, because history and undo refer to them."""
    with transaction(db):
        db.execute(update(schema.parents).values(default_location_id=PANTRY))
        db.execute(update(schema.lots).where(schema.lots.c.location_id == FREEZER).values(count=0))
    response = anyone.post(f"/settings/locations/{FREEZER}/delete")
    assert response.status_code == 409
    assert "“Freezer” cannot be deleted: part of the history" in response.text
    assert_unchanged(db)


def test_delete_location_of_the_inbox(anyone: TestClient, db: Connection) -> None:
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
    assert anyone.post(f"/settings/locations/{FRIDGE}/delete").status_code == 409
    assert_unchanged(db)


@pytest.mark.parametrize("is_admin", [True, False])
def test_the_only_location(stranger: TestClient, is_admin: bool) -> None:
    sign_in(stranger, "Sam", is_admin, household="Small")
    paths = re.findall(r'action="([^"]*/delete)"', stranger.get("/settings").text)
    assert len(paths) == 4
    for path in paths[:3]:
        assert stranger.post(path).status_code == 303
    page = stranger.get("/settings").text
    assert "The only location" in page and "/delete" not in page
    refused = stranger.post(paths[3])
    assert refused.status_code == 409
    assert "cannot be deleted: it is the only location" in refused.text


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
    assert headings(stranger.get("/settings").text) == ["Locations", "Export"]
    assert stranger.post("/settings/invites").status_code == 403
    forged = stranger.post("/server/open-food-facts/update", headers={"Origin": "null"})
    assert forged.status_code == 403


def test_open_food_facts(admin: TestClient) -> None:
    sign_in(admin, "Ada", is_admin=True, is_server_admin=True)
    page = admin.get("/server").text
    assert "local copy is switched off" in page
    assert "0 records" in page
    assert "Import now" not in page

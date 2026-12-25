"""Signing in with passkeys, invites, and who may do what, on a server in public."""

import re
from collections.abc import Callable, Generator
from datetime import timedelta
from pathlib import Path
from typing import Any
from uuid import UUID, uuid4

import pytest
from authenticator import (
    ORIGIN,
    SAME_SITE,
    Authenticator,
    accept,
    link_in,
    open_link,
    options_in,
    sign_in,
)
from conftest import scripts
from fastapi import FastAPI
from fastapi.testclient import TestClient
from pydantic import ValidationError
from sqlalchemy import Connection, Engine, func, select, update
from test_auth import APP, VERIFIER
from typer.testing import CliRunner

from tinkeeper import admin, auth, invites, passkeys
from tinkeeper.app import create_app
from tinkeeper.cli import app as cli
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import transaction
from tinkeeper.errors import TinkeeperError
from tinkeeper.schema import dev_users, households, login_codes, sessions, users


@pytest.fixture
def settings(tmp_path: Path) -> Settings:
    return Settings(data_dir=tmp_path, public_url=ORIGIN)


@pytest.fixture
def app(settings: Settings) -> Generator[FastAPI]:
    app = create_app(settings)
    yield app
    app.state.engine.dispose()


@pytest.fixture
def db(app: FastAPI) -> Generator[Connection]:
    """Empty, unlike in the other tests."""
    engine: Engine = app.state.engine
    with engine.connect() as connection:
        yield connection


class Person:
    """With a browser and a device that holds their passkeys."""

    def __init__(self, app: FastAPI, name: str) -> None:
        self.name = name
        self.device = Authenticator()
        self.browser = TestClient(app, base_url=ORIGIN, follow_redirects=False)

    def accept(self, link: str, household: str = "") -> Any:
        return accept(self.browser, link, self.name, household, self.device)

    def sign_in(self, query: str = "") -> Any:
        return sign_in(self.browser, self.device, query)

    def get(self, path: str) -> Any:
        return self.browser.get(path)

    def post(self, path: str, **data: str) -> Any:
        return self.browser.post(path, data=data, headers=SAME_SITE)

    @property
    def id(self) -> UUID:
        return UUID(bytes=self.device.credentials[0].user_id)


type Meet = Callable[[str], Person]


@pytest.fixture
def meet(app: FastAPI) -> Meet:
    return lambda name: Person(app, name)


@pytest.fixture
def ada(meet: Meet, db: Connection, settings: Settings) -> Person:
    """The first person in a household."""
    person = meet("Ada")
    link = invites.invite_to_new_household(db, settings, None)
    assert person.accept(link, "Number 5").headers["location"] == "/welcome"
    return person


@pytest.fixture
def bob(meet: Meet, ada: Person) -> Person:
    """A member of the same household."""
    person = meet("Bob")
    assert person.accept(link_in(ada.post("/settings/invites"))).status_code == 303
    return person


@pytest.fixture
def eve(meet: Meet, db: Connection, settings: Settings) -> Person:
    """The administrator of another household."""
    person = meet("Eve")
    person.accept(invites.invite_to_new_household(db, settings, None), "Number 7")
    return person


def count(db: Connection, table: Any) -> int:
    db.rollback()
    return db.scalar(select(func.count()).select_from(table)) or 0


# Signing in


def test_sign_in(ada: Person) -> None:
    ada.post("/logout")
    assert ada.get("/").headers["location"] == "/login"
    response = ada.sign_in()
    assert (response.status_code, response.headers["location"]) == (303, "/")
    for part in ("HttpOnly", "SameSite=lax", "Secure"):
        assert part in response.headers["set-cookie"]
    assert "Ada (administrator)" in ada.get("/").text


def test_sign_in_to_the_app(ada: Person) -> None:
    query = "&".join(f"{name}={value.replace('&', '%26')}" for name, value in APP.items())
    query = "?" + query.replace("+", "%2B")
    ada.post("/logout")
    assert "/login/passkey?client=app&amp;state=s%26t" in ada.get(f"/login{query}").text
    response = ada.sign_in(query)
    assert response.headers["location"].startswith("tinkeeper://login?code=")
    assert "tinkeeper_session" not in ada.browser.cookies
    code = response.headers["location"].split("code=")[1].split("&")[0]
    body = {"code": code, "code_verifier": VERIFIER}
    session = ada.browser.post("/api/v1/session", json=body).json()
    assert session["user"] == {"id": str(ada.id), "name": "Ada", "is_admin": True}


def test_failing_in_the_app_leads_back_to_it(ada: Person) -> None:
    ada.device.verifies = False
    query = f"?client=app&state=x&code_challenge={'x' * 43}"
    response = ada.sign_in(query)
    assert response.status_code == 400
    assert "client=app" in response.text


def refused(person: Person, passkey: str, message: str = "did not work") -> None:
    person.browser.cookies.clear()
    response = person.post("/login/passkey", passkey=passkey)
    assert response.status_code == 400
    assert message in response.text
    assert "tinkeeper_session" not in person.browser.cookies
    # It can be tried again right there.
    assert options_in(response)["challenge"]


def test_user_verification_is_required(ada: Person) -> None:
    ada.device.verifies = False
    refused(ada, ada.device.get(options_in(ada.get("/login"))))


def test_wrong_origin(ada: Person) -> None:
    ada.device.origin = "https://tinkeeper.example.com"
    refused(ada, ada.device.get(options_in(ada.get("/login"))))


def test_wrong_host(ada: Person) -> None:
    options = options_in(ada.get("/login")) | {"rpId": "example.com"}
    refused(ada, ada.device.get(options))


def test_challenge_works_once(ada: Person) -> None:
    answer = ada.device.get(options_in(ada.get("/login")))
    assert ada.post("/login/passkey", passkey=answer).status_code == 303
    refused(ada, answer, "took too long")


def test_challenge_expires(ada: Person, monkeypatch: pytest.MonkeyPatch) -> None:
    current = passkeys.time.time()
    answer = ada.device.get(options_in(ada.get("/login")))
    monkeypatch.setattr(passkeys.time, "time", lambda: current + 601)
    refused(ada, answer, "took too long")


def test_challenge_for_creating_a_passkey(ada: Person) -> None:
    challenge = options_in(ada.get("/account"))["challenge"]
    options = options_in(ada.get("/login")) | {"challenge": challenge}
    refused(ada, ada.device.get(options), "took too long")


@pytest.mark.parametrize("challenge", ["", "eA", "x" * 96])
def test_made_up_challenge(ada: Person, challenge: str) -> None:
    options = options_in(ada.get("/login")) | {"challenge": challenge}
    refused(ada, ada.device.get(options), "took too long")


def test_wrong_key(ada: Person, eve: Person) -> None:
    ada.device.credentials[0].key = eve.device.credentials[0].key
    refused(ada, ada.device.get(options_in(ada.get("/login"))))


def test_unknown_passkey(ada: Person) -> None:
    ada.device.create(options_in(ada.get("/account")) | {"excludeCredentials": []})
    refused(ada, ada.device.get(options_in(ada.get("/login"))), "not known here")


@pytest.mark.parametrize(
    "answer", ["", "x", "null", "[]", "{}", '{"response": {"clientDataJSON": "e30"}}', "\ud800"]
)
def test_nonsense(ada: Person, answer: str) -> None:
    if answer == "\ud800":
        answer = '{"response": {"clientDataJSON": "\\ud800"}}'
    refused(ada, answer)


def test_counter_has_to_go_up(ada: Person) -> None:
    ada.device.count = 5
    assert ada.sign_in().status_code == 303
    refused(ada, ada.device.get(options_in(ada.get("/login"))))
    ada.device.count = 6
    assert ada.sign_in().status_code == 303


def test_forms_from_other_sites(ada: Person) -> None:
    for path in ("/login/passkey", "/invite", "/invite/accept", "/account/passkeys", "/confirm"):
        response = ada.browser.post(path, headers={"Origin": "https://evil.example"})
        assert response.status_code == 403


def test_script_is_only_allowed_where_it_is_used(ada: Person) -> None:
    for path in ("/login", "/invite", "/account", "/confirm"):
        response = ada.get(path)
        assert "script-src 'self';" in response.headers["content-security-policy"]
        assert "unsafe" not in response.headers["content-security-policy"]
        own = ["app.js"] if path in ("/account", "/confirm") else []
        assert scripts(response.text) == [*own, "tinkeeper.js"]
        assert re.search(r"\son\w+=", response.text) is None
    for path in ("/", "/history", "/settings", "/welcome"):
        response = ada.get(path)
        assert "script-src 'self';" in response.headers["content-security-policy"]
        assert scripts(response.text) == ["app.js"]
    script = ada.get("/static/tinkeeper.js")
    assert script.headers["content-type"].startswith("text/javascript")


# Invites


def test_new_household(meet: Meet, db: Connection, settings: Settings) -> None:
    person = meet("Ada")
    link = invites.invite_to_new_household(db, settings, None)
    page = open_link(person.browser, link)
    assert "Name of the household" in page.text
    # Opening it does not use it up.
    assert open_link(person.browser, link).status_code == 200
    assert (count(db, users), count(db, households)) == (0, 0)

    person.accept(link, "Number <5>")
    db.rollback()
    row = db.execute(select(users, households).join_from(users, households)).one()
    assert (row.id, row.name, row.is_admin) == (person.id, "Ada", True)
    assert row.name_1 == "Number <5>"
    assert [place.name for place in admin.list_locations(db, row.household_id)] == [
        "Cellar",
        "Freezer",
        "Fridge",
        "Pantry",
    ]
    welcome = person.get("/welcome").text
    assert "tinkeeper://connect?server=https%3A%2F%2Ftinkeeper.example.org" in welcome


def test_join(ada: Person, bob: Person, db: Connection) -> None:
    assert "Bob (" not in bob.get("/").text
    people = {row.name: row.is_admin for row in db.execute(select(users))}
    assert people == {"Ada": True, "Bob": False}
    assert count(db, households) == 1
    assert "Ada" not in bob.get("/settings").text
    assert "Bob" in ada.get("/settings").text


def test_joining_needs_no_household_name(meet: Meet, ada: Person, db: Connection) -> None:
    link = link_in(ada.post("/settings/invites"))
    meet("Bob").accept(link, "Mine")
    assert db.scalars(select(households.c.name)).all() == ["Number 5"]


@pytest.mark.parametrize("name", ["", "  ", "x" * 201])
def test_invalid_names(meet: Meet, db: Connection, settings: Settings, name: str) -> None:
    link = invites.invite_to_new_household(db, settings, None)
    person = meet(name)
    response = person.accept(link, "Home")
    assert response.status_code == 422
    assert "Enter a name" in response.text and 'value="Home"' in response.text
    person = meet("Ada")
    assert person.accept(link, name).status_code == 422
    assert person.accept(link, "Home").status_code == 303


def dead(response: Any) -> None:
    assert response.status_code == 404
    assert "was used already, has expired or was withdrawn" in response.text
    assert "set-cookie" not in response.headers


def test_link_works_once(meet: Meet, db: Connection, settings: Settings) -> None:
    link = invites.invite_to_new_household(db, settings, None)
    late, page = meet("Late"), None
    page = open_link(late.browser, link)
    meet("Ada").accept(link, "Home")
    dead(open_link(late.browser, link))
    data = {"token": link.partition("#")[2], "name": "Late", "household": "Home"}
    dead(late.post("/invite/accept", passkey=late.device.create(options_in(page)), **data))
    assert count(db, users) == 1


def test_link_expires(meet: Meet, ada: Person, db: Connection) -> None:
    join = link_in(ada.post("/settings/invites"))
    recovery = link_in(ada.post(f"/settings/users/{ada.id}/recover"))
    kept = {
        row.kind: row.expires_at - row.created_at for row in db.execute(select(invites.invites))
    }
    assert kept == {"join": timedelta(days=7), "recovery": timedelta(hours=24)}
    with transaction(db):
        db.execute(update(invites.invites).values(expires_at=now()))
    for link in (join, recovery):
        dead(open_link(meet("Late").browser, link))


def test_withdrawn_link(meet: Meet, ada: Person) -> None:
    link = link_in(ada.post("/settings/invites"))
    page = ada.get("/settings").text
    assert "Link to join" in page
    found = re.search(r'action="(/settings/invites/[^"]*/delete)"', page)
    assert found is not None
    assert ada.post(found[1]).headers["location"] == "/settings?done=invite-withdrawn"
    dead(open_link(meet("Late").browser, link))
    assert ada.post(found[1]).status_code == 404


@pytest.mark.parametrize("token", ["", "x", "\U0001f600"])
def test_made_up_link(ada: Person, token: str) -> None:
    dead(ada.post("/invite", token=token))
    dead(ada.post("/invite/accept", token=token))


def test_only_a_hash_is_stored(ada: Person, db: Connection) -> None:
    token = link_in(ada.post("/settings/invites")).partition("#")[2]
    assert db.scalars(select(invites.invites.c.token_hash)).all() == [auth.hash_secret(token)]


def test_passkey_made_elsewhere(meet: Meet, db: Connection, settings: Settings) -> None:
    link = invites.invite_to_new_household(db, settings, None)
    person = meet("Ada")
    person.device.origin = "https://evil.example"
    assert person.accept(link, "Home").status_code == 400
    person.device.origin, person.device.verifies = ORIGIN, False
    assert person.accept(link, "Home").status_code == 400
    assert (count(db, users), count(db, households)) == (0, 0)
    # The link was not used up by this.
    person.device.verifies = True
    assert person.accept(link, "Home").status_code == 303


def test_recovery(meet: Meet, ada: Person, bob: Person, db: Connection) -> None:
    link = link_in(ada.post(f"/settings/users/{bob.id}/recover"))
    assert "New passkey for Bob" in ada.get("/settings").text
    again = meet("Someone")
    assert "Welcome back, Bob" in open_link(again.browser, link).text
    assert again.accept(link).headers["location"] == "/account"
    assert again.id == bob.id
    assert count(db, users) == 2
    page = again.get("/account").text
    assert page.count("Created <time") == 2
    # Bob can see if somebody else has used the link.
    assert "Passkey, with a link from Ada" in page
    # The old one still works.
    assert bob.sign_in().status_code == 303
    dead(open_link(again.browser, link))


def test_recovery_needs_the_passkey_of_its_page(ada: Person, bob: Person, eve: Person) -> None:
    link = link_in(ada.post(f"/settings/users/{bob.id}/recover"))
    answer = eve.device.create(options_in(eve.get("/account")) | {"excludeCredentials": []})
    response = eve.post("/invite/accept", token=link.partition("#")[2], passkey=answer)
    assert response.status_code == 400
    assert "for someone else" in response.text
    assert open_link(bob.browser, link).status_code == 200


# Members


def test_members_cannot_manage(ada: Person, bob: Person) -> None:
    for path in (
        "/settings/name",
        "/settings/invites",
        f"/settings/invites/{uuid4()}/delete",
        f"/settings/users/{ada.id}/remove",
        f"/settings/users/{ada.id}/recover",
        f"/settings/users/{bob.id}/role",
    ):
        assert bob.post(path, name="x", is_admin="true").status_code == 403


def test_other_households(ada: Person, eve: Person, meet: Meet, db: Connection) -> None:
    assert "Ada" not in eve.get("/settings").text
    ada.post("/settings/invites")
    invite_id = db.scalar(select(invites.invites.c.id))
    assert "Link to join" not in eve.get("/settings").text
    for path in (
        f"/settings/invites/{invite_id}/delete",
        f"/settings/users/{ada.id}/recover",
        f"/settings/users/{ada.id}/remove",
        f"/settings/users/{ada.id}/role",
    ):
        assert eve.post(path, is_admin="true").status_code == 404
    guest = meet("Guest")
    guest.accept(link_in(eve.post("/settings/invites")))
    assert "Guest" in eve.get("/settings").text
    assert "Guest" not in ada.get("/settings").text


def test_roles(ada: Person, bob: Person) -> None:
    assert ada.post(f"/settings/users/{bob.id}/role", is_admin="true").status_code == 303
    assert bob.get("/settings").status_code == 200
    link = link_in(bob.post("/settings/invites"))
    assert ada.post(f"/settings/users/{bob.id}/role").status_code == 303
    assert "Ada" not in bob.get("/settings").text
    # What they made as administrator does not work any more either.
    dead(open_link(bob.browser, link))


def test_last_administrator(ada: Person, bob: Person) -> None:
    for path in ("role", "remove"):
        response = ada.post(f"/settings/users/{ada.id}/{path}")
        assert response.status_code == 422
        assert "This is the last administrator" in response.text
    assert ada.get("/settings").status_code == 200
    ada.post(f"/settings/users/{bob.id}/role", is_admin="true")
    assert ada.post(f"/settings/users/{ada.id}/remove").status_code == 303
    assert ada.get("/").headers["location"] == "/login"
    # Someone who was removed does not count.
    assert bob.post(f"/settings/users/{bob.id}/remove").status_code == 422


def test_removed_member(ada: Person, bob: Person, meet: Meet, db: Connection) -> None:
    code = auth.start_app_login(db, bob.id, "x" * 43)
    link = link_in(ada.post(f"/settings/users/{bob.id}/recover"))
    answer = bob.device.get(options_in(meet("x").get("/login")))
    assert f"Remove {bob.name}?" in ada.get(f"/settings/users/{bob.id}/remove").text
    ada.post(f"/settings/users/{bob.id}/remove")

    assert "Bob" not in ada.get("/settings").text
    assert bob.get("/").headers["location"] == "/login"
    refused(bob, answer, "not known here")
    dead(open_link(bob.browser, link))
    body = {"code": code, "code_verifier": VERIFIER}
    assert bob.browser.post("/api/v1/session", json=body).status_code == 400
    row = db.execute(select(users).where(users.c.id == bob.id)).one()
    assert (row.name, row.removed_at is not None) == ("Bob", True)
    for path in ("role", "remove", "recover", "end-sessions"):
        response = ada.post(f"/settings/users/{bob.id}/{path}", is_admin="true")
        assert response.status_code == 404


def test_removed_while_making_a_link(
    ada: Person, bob: Person, db: Connection, settings: Settings
) -> None:
    """The request began before the removal and gets to the database after it."""
    ada.post(f"/settings/users/{bob.id}/role", is_admin="true")
    token = bob.browser.cookies["tinkeeper_session"]
    session = auth.find_session(db, token, "web")
    home = session.household_id
    ada.post(f"/settings/users/{bob.id}/remove")

    creator = invites.Creator(session.user)
    on_server = invites.Creator(session.user, as_server_admin=True)
    for late in (
        lambda: invites.invite_to_join(db, settings, home, creator),
        lambda: invites.recover(db, settings, home, ada.id, creator),
        lambda: invites.invite_to_new_household(db, settings, on_server),
        lambda: admin.set_admin(db, home, bob.id, True, by=bob.id),
        lambda: admin.remove_user(db, home, ada.id, by=bob.id),
    ):
        with pytest.raises(TinkeeperError, match="Only administrators|Sign in"):
            late()
    assert count(db, invites.invites) == 0


def test_rename_household(ada: Person, eve: Person) -> None:
    assert ada.post("/settings/name", name=" Number  6 ").status_code == 303
    assert 'value="Number 6"' in ada.get("/settings").text
    assert 'value="Number 7"' in eve.get("/settings").text
    response = ada.post("/settings/name", name=" ")
    assert response.status_code == 422 and "Enter a name" in response.text


# Account


def test_change_name(bob: Person, ada: Person) -> None:
    assert bob.post("/account/name", name="Robert").status_code == 303
    assert "Robert" in ada.get("/settings").text
    assert bob.post("/account/name", name="").status_code == 422


def add_passkey(person: Person) -> Any:
    """On another device."""
    options = options_in(person.get("/account"))
    assert len(options["excludeCredentials"]) >= 1
    return person.post("/account/passkeys", name="Phone", passkey=Authenticator().create(options))


def passkey_paths(person: Person) -> list[str]:
    return re.findall(r'action="(/account/passkeys/[^"]*/delete)"', person.get("/account").text)


def test_passkeys(bob: Person, eve: Person, db: Connection) -> None:
    only = passkeys.list_passkeys(db, bob.id)[0].id
    assert passkey_paths(bob) == []
    response = bob.post(f"/account/passkeys/{only}/delete")
    assert response.status_code == 422 and "your only passkey" in response.text

    assert add_passkey(bob).headers["location"] == "/account?done=passkey-added"
    first = f"/account/passkeys/{only}/delete"
    assert len(passkey_paths(bob)) == 2 and first in passkey_paths(bob)
    assert eve.post(first).status_code == 404
    assert bob.post(first).status_code == 303
    assert passkey_paths(bob) == []
    refused(bob, bob.device.get(options_in(bob.get("/login"))), "not known here")


def test_passkey_of_someone_else(bob: Person, eve: Person) -> None:
    answer = Authenticator().create(options_in(eve.get("/account")))
    response = bob.post("/account/passkeys", passkey=answer)
    assert response.status_code == 400
    assert "for someone else" in response.text


def test_sessions(bob: Person, eve: Person, app: FastAPI, db: Connection) -> None:
    here = TestClient(app, base_url=ORIGIN, follow_redirects=False)
    assert sign_in(here, bob.device).status_code == 303
    page = here.get("/account").text
    (path,) = re.findall(r'action="(/account/sessions/[^"]*/end)"', page)
    assert eve.post(path).status_code == 404
    assert bob.get("/").status_code == 200
    assert here.post(path, headers=SAME_SITE).status_code == 303
    assert bob.get("/").status_code == 303
    assert here.get("/").status_code == 200
    db.rollback()


# The administrator of the server


def test_the_first_in_a_household_has_no_rights_on_the_server(ada: Person) -> None:
    assert 'href="/server"' not in ada.get("/").text
    assert ada.get("/server").status_code == 403
    for path in ("/server/invites", "/server/open-food-facts/update"):
        assert ada.post(path).status_code == 403


@pytest.fixture
def owner(meet: Meet, db: Connection, settings: Settings) -> Person:
    """The one who has set up the server."""
    person = meet("Olga")
    link = invites.set_up(db, settings)
    assert "Set up this server" in open_link(person.browser, link).text
    assert person.accept(link, "Number 5").headers["location"] == "/welcome"
    return person


def test_set_up(owner: Person, meet: Meet, db: Connection, settings: Settings) -> None:
    assert owner.get("/server").status_code == 200
    assert owner.get("/settings").status_code == 200
    guest = meet("Bob")
    guest.accept(link_in(owner.post("/settings/invites")))
    assert guest.get("/server").status_code == 403
    # Only for the first one.
    with pytest.raises(TinkeeperError, match="has an administrator already"):
        invites.set_up(db, settings)


def test_only_the_latest_setup_link_works(meet: Meet, db: Connection, settings: Settings) -> None:
    earlier, link = invites.set_up(db, settings), invites.set_up(db, settings)
    dead(open_link(meet("Late").browser, earlier))
    ada = meet("Ada")
    ada.accept(invites.invite_to_new_household(db, settings, None), "Number 5")
    household_id = db.scalars(select(households.c.id)).one()
    admin.set_server_admin(db, household_id, ada.id, True)
    dead(open_link(meet("Late").browser, link))


def later(db: Connection, person: Person, age: timedelta = timedelta(minutes=11)) -> None:
    """Some time after signing in."""
    with transaction(db):
        old = update(sessions).where(sessions.c.user_id == person.id)
        db.execute(old.values(created_at=now() - age))


def confirm(person: Person, device: Authenticator | None = None, then: str = "server") -> Any:
    options = options_in(person.get(f"/confirm?then={then}"))
    answer = (device or person.device).get(options)
    return person.post(f"/confirm?then={then}", passkey=answer)


def test_server_page_needs_a_recent_passkey(owner: Person, db: Connection) -> None:
    later(db, owner, timedelta(minutes=9))
    assert owner.get("/server").status_code == 200
    later(db, owner)
    assert owner.get("/server").headers["location"] == "/confirm?then=server"
    response = owner.post("/server/invites")
    assert response.headers["location"] == "/confirm?then=server"
    assert count(db, invites.invites) == 0
    # The rest still works, and it says where to go.
    assert 'href="/server"' in owner.get("/settings").text

    stolen = owner.browser.cookies[auth.SESSION_COOKIE]
    response = confirm(owner)
    assert (response.status_code, response.headers["location"]) == (303, "/server")
    assert owner.get("/server").status_code == 200
    # A copy of the old session gains nothing by it.
    db.rollback()
    with pytest.raises(TinkeeperError, match="Sign in"):
        auth.find_session(db, stolen, "web")


def test_confirming_as_someone_else(owner: Person, eve: Person, db: Connection) -> None:
    later(db, owner)
    options = options_in(owner.get("/confirm?then=server"))
    assert len(options["allowCredentials"]) == 1
    response = confirm(owner, eve.device)
    assert response.status_code == 400 and "for someone else" in response.text
    owner.device.verifies = False
    assert confirm(owner).status_code == 400
    assert owner.get("/server").headers["location"] == "/confirm?then=server"


def test_confirming_leads_nowhere_else(ada: Person) -> None:
    assert confirm(ada, then="https://evil.example").headers["location"] == "/"
    assert "evil" not in ada.get("/confirm?then=https://evil.example").text


def test_new_passkeys_need_a_recent_one(bob: Person, db: Connection) -> None:
    """Or a stolen session could make itself a passkey, and be recent with it."""
    later(db, bob)
    page = bob.get("/account")
    assert "data-options" not in page.text and 'href="/confirm?then=account"' in page.text
    for path in ("/login", "/confirm"):
        options = options_in(bob.get(path))
        made_up = {"id": passkeys.base64url_to_bytes("eA").hex()}
        options |= {
            "rp": {"id": options["rpId"]},
            "user": made_up,
            "authenticatorSelection": {"userVerification": "required", "residentKey": "required"},
        }
        response = bob.post("/account/passkeys", passkey=Authenticator().create(options))
        assert response.status_code == 400
    assert confirm(bob, then="account").headers["location"] == "/account"
    assert add_passkey(bob).headers["location"] == "/account?done=passkey-added"


def test_others_cannot_become_the_administrator_of_the_server(
    owner: Person, meet: Meet, db: Connection, settings: Settings
) -> None:
    """Neither one of the same household nor another one of the server."""
    bob = meet("Bob")
    bob.accept(link_in(owner.post("/settings/invites")))
    owner.post(f"/settings/users/{bob.id}/role", is_admin="true")
    page = bob.get("/settings").text
    assert f"/settings/users/{owner.id}/role" in page
    assert "Someone marked “Server”" in page
    for path in ("recover", "remove"):
        assert f"/settings/users/{owner.id}/{path}" not in page
        response = bob.post(f"/settings/users/{owner.id}/{path}")
        assert response.status_code == 422
        assert "administrator of the server" in response.text
    assert count(db, invites.invites) == 0

    home = db.scalars(select(households.c.id)).one()
    admin.set_server_admin(db, home, bob.id, True)
    bob.accept(invites.recover(db, settings, home, bob.id, None))
    path = f"/server/households/{home}"
    assert "/recover" not in bob.get(path).text
    assert bob.post(f"{path}/users/{owner.id}/recover").status_code == 422
    # On the command line it works.
    again = meet("x")
    again.accept(invites.recover(db, settings, home, owner.id, None))
    assert again.get("/server").status_code == 200


def test_link_from_before_the_rights(ada: Person, bob: Person, meet: Meet, db: Connection) -> None:
    """Ada could wait with it until Bob is an administrator of the server."""
    link = link_in(ada.post(f"/settings/users/{bob.id}/recover"))
    home = db.scalars(select(households.c.id)).one()
    admin.set_server_admin(db, home, bob.id, True)
    dead(open_link(meet("x").browser, link))
    # And has to sign in again.
    assert bob.get("/").headers["location"] == "/login"


def test_passkey_from_before_the_rights(
    ada: Person, bob: Person, meet: Meet, db: Connection
) -> None:
    """Ada could use a link to Bob's account herself, and remove its traces."""
    ada_as_bob = meet("Bob")
    ada_as_bob.accept(link_in(ada.post(f"/settings/users/{bob.id}/recover")))
    code = auth.start_app_login(db, bob.id, "x" * 43)
    home = db.scalars(select(households.c.id)).one()
    admin.set_server_admin(db, home, bob.id, True)
    refused(ada_as_bob, ada_as_bob.device.get(options_in(meet("x").get("/login"))), "not known")
    assert passkeys.list_passkeys(db, bob.id) == []
    assert not db.execute(select(login_codes)).first(), code


def test_links_of_a_former_administrator(
    owner: Person, eve: Person, meet: Meet, db: Connection
) -> None:
    home = select(users.c.household_id)
    theirs = db.scalars(home.where(users.c.id == eve.id)).one()
    link = link_in(owner.post(f"/server/households/{theirs}/users/{eve.id}/recover"))
    db.rollback()
    ours = db.scalars(home.where(users.c.id == owner.id)).one()
    admin.set_server_admin(db, ours, owner.id, False)
    dead(open_link(meet("x").browser, link))


def test_changing_who_has_access_needs_a_recent_passkey(
    ada: Person, bob: Person, db: Connection
) -> None:
    """Or a stolen session would be enough to get in for good, or to lock people out."""
    assert add_passkey(ada).status_code == 303
    (first, _) = passkey_paths(ada)
    members = "/settings/users"
    changes = {
        first: "account",
        "/settings/invites": "settings",
        f"{members}/{ada.id}/recover": "settings",
        f"{members}/{bob.id}/role": "settings",
        f"{members}/{bob.id}/remove": "settings",
    }
    later(db, ada)
    before = [count(db, table) for table in (invites.invites, users, passkeys.passkeys)]
    for path, then in changes.items():
        response = ada.post(path, is_admin="true")
        assert response.headers["location"] == f"/confirm?then={then}"
    assert [count(db, table) for table in (invites.invites, users, passkeys.passkeys)] == before
    assert "Ada" not in bob.get("/settings").text
    # The rest does not need it.
    assert ada.post("/settings/locations", name="Attic").status_code == 303
    assert confirm(ada, ada.device, "settings").headers["location"] == "/settings"
    assert ada.post("/settings/invites").status_code == 200


def test_passkey_names_are_cleaned(ada: Person, db: Connection) -> None:
    options = options_in(ada.get("/account"))
    data = {"name": "x\x1b[2K\r\n iPhone", "passkey": Authenticator().create(options)}
    ada.post("/account/passkeys", **data)
    # Both can be from the same second.
    assert "x[2K iPhone" in {passkey.name for passkey in passkeys.list_passkeys(db, ada.id)}


def test_challenge_for_a_new_passkey_works_once(ada: Person) -> None:
    options = options_in(ada.get("/account"))
    for status in (303, 400):
        answer = Authenticator().create(options)
        assert ada.post("/account/passkeys", passkey=answer).status_code == status


def test_someone_removed_has_no_session(bob: Person, db: Connection) -> None:
    """Even if one was left."""
    with transaction(db):
        db.execute(update(users).where(users.c.id == bob.id).values(removed_at=now()))
    assert bob.get("/").headers["location"] == "/login"


def test_development_login_is_off_in_public(owner: Person, meet: Meet, db: Connection) -> None:
    before = count(db, users)
    data = {"name": "Olga", "household": "Number 5", "is_admin": "true", "is_server_admin": "true"}
    for person in (meet("Stranger"), owner):
        response = person.post("/login", **data)
        assert response.status_code == 405
        assert "set-cookie" not in response.headers
    assert "Development login" not in meet("Stranger").get("/login").text
    assert count(db, users) == before


def test_setup_link_expires(meet: Meet, db: Connection, settings: Settings) -> None:
    link = invites.set_up(db, settings)
    row = db.execute(select(invites.invites)).one()
    assert row.expires_at - row.created_at == timedelta(hours=24)
    with transaction(db):
        db.execute(update(invites.invites).values(expires_at=now()))
    dead(open_link(meet("Late").browser, link))


def test_the_app_has_no_rights_on_the_server(owner: Person, db: Connection) -> None:
    token, _ = auth.create_session(db, owner.id, "app", timedelta(days=1))
    session = auth.find_session(db, token, "app")
    assert not session.is_server_admin and not session.is_recent
    db.rollback()


def test_server_page(owner: Person, eve: Person, meet: Meet) -> None:
    page = owner.get("/server").text
    assert "Number 5" in page and "Number 7" in page
    link = link_in(owner.post("/server/invites"))
    page = owner.get("/server").text
    assert "Link to a new household" in page
    assert "Link to" not in owner.get("/settings").text.replace("Link to join", "")
    assert "Link to a new household" not in eve.get("/settings").text
    (path,) = re.findall(r'action="(/server/invites/[^"]*/delete)"', page)
    assert owner.post(path).status_code == 303
    dead(open_link(meet("Late").browser, link))
    assert owner.post(path).status_code == 404


def test_recovery_in_any_household(owner: Person, eve: Person, meet: Meet, db: Connection) -> None:
    household_id = db.scalar(select(users.c.household_id).where(users.c.id == eve.id))
    path = f"/server/households/{household_id}"
    assert "Eve" in owner.get(path).text
    link = link_in(owner.post(f"{path}/users/{eve.id}/recover"))
    again = meet("x")
    again.accept(link)
    assert again.id == eve.id
    assert owner.post(f"{path}/users/{owner.id}/recover").status_code == 404
    assert owner.get(f"/server/households/{uuid4()}").status_code == 404


# On the command line


def run(settings: Settings, *arguments: str) -> tuple[int, str, str]:
    env = {
        "TINKEEPER_DATA_DIR": str(settings.data_dir),
        "TINKEEPER_PUBLIC_URL": settings.public_url,
    }
    result = CliRunner().invoke(cli, list(arguments), env=env)
    return result.exit_code, result.stdout.strip(), result.stderr


def test_invite_command(settings: Settings, meet: Meet) -> None:
    code, link, _ = run(settings, "invite")
    assert code == 0
    ada = meet("Ada")
    ada.accept(link, "Home")
    code, link, _ = run(settings, "invite", "--household", "home")
    assert code == 0 and "Join “Home”" in open_link(ada.browser, link).text
    code, link, _ = run(settings, "invite", "--household", "Home", "--recover", "ada")
    assert code == 0 and "Welcome back, Ada" in open_link(ada.browser, link).text
    assert run(settings, "invite", "--recover", "ada")[0] == 2
    code, link, errors = run(settings, "invite", "--household", "Hme")
    assert (code, link) == (1, "") and "Home" in errors

    ada.accept(run(settings, "invite")[1], "Home")
    code, link, errors = run(settings, "invite", "--household", "Home")
    assert (code, link) == (1, "") and "more than one" in errors


def test_server_admin_commands(settings: Settings, meet: Meet) -> None:
    olga = meet("Olga")
    code, link, _ = run(settings, "setup")
    assert code == 0
    olga.accept(link, "Home")
    code, link, errors = run(settings, "setup")
    assert (code, link) == (1, "") and "tinkeeper server-admin" in errors
    bob = meet("Bob")
    bob.accept(link_in(olga.post("/settings/invites")))
    code, output, _ = run(settings, "server-admin", "bob", "--household", "Home")
    assert code == 0 and "passkeys were removed" in output
    assert run(settings, "server-admin", "bob", "--household", "Home")[0] == 1
    refused(bob, bob.device.get(options_in(bob.get("/login"))), "not known here")
    bob.accept(output.splitlines()[-1])
    assert bob.get("/server").status_code == 200
    unused = link_in(bob.post("/server/invites"))
    assert run(settings, "server-admin", "bob", "--household", "Home", "--remove")[0] == 0
    dead(open_link(bob.browser, unused))
    bob.sign_in()
    assert bob.get("/server").status_code == 403
    assert run(settings, "server-admin", "Eve", "--household", "Home")[0] == 1


# Settings


@pytest.mark.parametrize(
    ("typed", "expected"),
    [
        ("https://Food.example.org/", "https://food.example.org"),
        ("https://food.example.org:443", "https://food.example.org"),
        ("https://food.example.org:8443", "https://food.example.org:8443"),
        ("http://localhost:8377", "http://localhost:8377"),
    ],
)
def test_public_address(typed: str, expected: str) -> None:
    settings = Settings(public_url=typed)
    assert settings.public_url == expected
    assert settings.host == expected.split("//")[1].split(":")[0]


@pytest.mark.parametrize(
    "typed",
    [
        "",
        "food.example.org",
        "http://food.example.org",
        "http://127.0.0.1:8377",
        "https://127.0.0.1",
        "https://food.example.org/app",
        "https://user@food.example.org",
        "https://food.example.org?x=1",
        "https://food.example.org:x",
    ],
)
def test_wrong_public_address(typed: str) -> None:
    with pytest.raises(ValidationError):
        Settings(public_url=typed)


def test_development_login_in_public() -> None:
    with pytest.raises(ValidationError, match="cannot be used in public"):
        Settings(public_url=ORIGIN, dev_login=True)


def test_links_made_during_development_end_with_it(tmp_path: Path) -> None:
    address = "http://localhost:8377"
    settings = Settings(data_dir=tmp_path, dev_login=True, public_url=address)
    with TestClient(create_app(settings), base_url=address, headers=SAME_SITE) as browser:
        data = {"name": "Ada", "household": "Home", "is_admin": "true"}
        browser.post("/login", data=data)
        page = browser.post("/settings/invites").text
        token = page.split("/invite#")[1].split('"')[0]
        assert browser.post("/invite", data={"token": token}).status_code == 200
    public = Settings(data_dir=tmp_path, public_url=ORIGIN)
    with TestClient(create_app(public), base_url=ORIGIN, headers=SAME_SITE) as browser:
        dead(browser.post("/invite", data={"token": token}))


def test_rights_on_the_server_end_with_the_development_login(tmp_path: Path) -> None:
    address = "http://localhost:8377"
    settings = Settings(data_dir=tmp_path, dev_login=True, public_url=address)
    app = create_app(settings)
    with TestClient(app, base_url=address, headers=SAME_SITE) as browser:
        data = {"name": "Ada", "household": "Home", "is_server_admin": "true"}
        browser.post("/login", data=data)
        assert browser.get("/server").status_code == 200
    # It does not count as one who has set up the server.
    assert run(settings, "setup")[0] == 0
    code, _, errors = run(settings, "server-admin", "Ada", "--household", "Home")
    assert code == 1 and "development login" in errors
    public = create_app(Settings(data_dir=tmp_path, public_url=ORIGIN))
    with public.state.engine.connect() as db:
        assert db.scalars(select(users.c.is_server_admin)).all() == [False]


def test_development_away_from_the_public_address(tmp_path: Path) -> None:
    settings = Settings(data_dir=tmp_path, dev_login=True, public_url="http://localhost:8377")
    app = create_app(settings)
    for address, works in (("http://localhost:8377", True), ("http://127.0.0.1:8377", False)):
        page = TestClient(app, base_url=address).get("/login").text
        assert ("Sign in with a passkey" in page) == works
        assert "Development login" in page


def test_nothing_is_left_of_someone_removed(ada: Person, bob: Person, db: Connection) -> None:
    ada.post(f"/settings/users/{bob.id}/remove")
    db.rollback()
    for table in (sessions, login_codes, dev_users, passkeys.passkeys):
        assert not db.execute(select(table).where(table.c.user_id == bob.id)).first()


def test_links_need_an_address(db: Connection, settings: Settings) -> None:
    without = settings.model_copy(update={"public_url": None})
    with pytest.raises(TinkeeperError, match="TINKEEPER_PUBLIC_URL"):
        invites.invite_to_new_household(db, without, None)

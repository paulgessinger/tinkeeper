import hashlib
from base64 import b64decode, urlsafe_b64encode
from collections.abc import Generator
from pathlib import Path
from time import time
from typing import Any, cast
from urllib.parse import parse_qs, unquote_plus, urlsplit

import httpx2
import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric.ec import SECP256R1, generate_private_key
from fastapi import FastAPI
from fastapi.testclient import TestClient
from jwt.algorithms import ECAlgorithm
from pydantic import SecretStr
from sqlalchemy import Engine, select

from tinkeeper.app import create_app
from tinkeeper.config import Settings
from tinkeeper.oidc import LoginAttempt, Provider
from tinkeeper.schema import identities, users

ISSUER = "https://id.example.org"
CLIENT = "tinkeeper-client"
SECRET = "s3cret/+&"
CALLBACK = "http://testserver/login/callback"
VERIFIER = "correct-horse-battery-staple-0123456789-abcdef"
CHALLENGE = urlsafe_b64encode(hashlib.sha256(VERIFIER.encode()).digest()).rstrip(b"=").decode()
APP = {"client": "app", "state": "s&t=a/t+e", "code_challenge": CHALLENGE}


class FakeProvider:
    """Behaves like Pocket ID, and checks what it is asked as strictly."""

    def __init__(self) -> None:
        self.key = generate_private_key(SECP256R1())
        self.key_id = "one"
        self.claims: dict[str, Any] = {}
        self.userinfo: dict[str, Any] = {}
        self.signs_with: Any = None
        self.is_down = False
        self.requests: list[str] = []
        self._codes: dict[str, dict[str, str]] = {}

    def authorize(self, url: str, person: dict[str, Any]) -> str:
        """The user signs in. Returns the address that the browser is sent back to."""
        query = {k: v[0] for k, v in parse_qs(urlsplit(url).query).items()}
        assert url.startswith(f"{ISSUER}/authorize?")
        assert query["client_id"] == CLIENT
        assert query["response_type"] == "code"
        assert query["code_challenge_method"] == "S256"
        assert "groups" in query["scope"].split()
        code = f"code-{len(self._codes)}"
        self._codes[code] = query
        self.claims = {
            "iss": ISSUER,
            "aud": CLIENT,
            "iat": int(time()),
            "exp": int(time()) + 60,
            "nonce": query["nonce"],
        } | person
        answer = httpx2.QueryParams({"code": code, "state": query["state"], "iss": ISSUER})
        return f"{query['redirect_uri']}?{answer}"

    def handle(self, request: httpx2.Request) -> httpx2.Response:
        self.requests.append(request.url.path)
        if self.is_down:
            raise httpx2.ConnectError("down")
        match request.url.path:
            case "/.well-known/openid-configuration":
                return httpx2.Response(
                    200,
                    json={
                        "issuer": ISSUER,
                        "authorization_endpoint": f"{ISSUER}/authorize",
                        "token_endpoint": f"{ISSUER}/token",
                        "userinfo_endpoint": f"{ISSUER}/userinfo",
                        "jwks_uri": f"{ISSUER}/jwks",
                    },
                )
            case "/jwks":
                public = ECAlgorithm.to_jwk(self.key.public_key(), as_dict=True)
                unknown = {"kty": "AKP", "kid": "new", "alg": "ML-DSA-65", "pub": "x"}
                return httpx2.Response(200, json={"keys": [unknown, public | {"kid": self.key_id}]})
            case "/token":
                return self._token(request)
            case "/userinfo":
                assert request.headers["authorization"] == "Bearer access"
                return httpx2.Response(200, json=self.userinfo)
            case _:
                return httpx2.Response(404, json={})

    def _token(self, request: httpx2.Request) -> httpx2.Response:
        user, _, password = (
            b64decode(request.headers["authorization"].removeprefix("Basic "))
            .decode()
            .partition(":")
        )
        assert (unquote_plus(user), unquote_plus(password)) == (CLIENT, SECRET)
        form = {k: v[0] for k, v in parse_qs(request.content.decode()).items()}
        login = self._codes.pop(form["code"], None)
        if login is None:
            return httpx2.Response(400, json={"error": "invalid_grant"})
        digest = hashlib.sha256(form["code_verifier"].encode()).digest()
        assert login["code_challenge"] == urlsafe_b64encode(digest).rstrip(b"=").decode()
        assert login["redirect_uri"] == form["redirect_uri"]
        key = self.signs_with or self.key
        token = jwt.encode(self.claims, key, "ES256", headers={"kid": self.key_id})
        return httpx2.Response(200, json={"id_token": token, "access_token": "access"})


@pytest.fixture
def fake() -> FakeProvider:
    return FakeProvider()


@pytest.fixture
def app(tmp_path: Path, fake: FakeProvider) -> Generator[FastAPI]:
    settings = Settings(
        data_dir=tmp_path,
        oidc_issuer=ISSUER,
        oidc_client_id=CLIENT,
        oidc_client_secret=SecretStr(SECRET),
        oidc_admin_groups=frozenset({"admins"}),
    )
    app = create_app(settings)
    app.state.oidc = Provider(settings, httpx2.MockTransport(fake.handle))
    yield app
    app.state.engine.dispose()


@pytest.fixture
def browser(app: FastAPI) -> Generator[TestClient]:
    with TestClient(app, follow_redirects=False) as client:
        yield client


ADA = {"sub": "ada-1", "name": "Ada", "groups": ["family", "admins"]}
BOB = {"sub": "bob-1", "name": "Bob", "groups": ["family"]}


def start(browser: TestClient, params: dict[str, str] | None = None) -> str:
    response = browser.get("/login/start", params=params)
    assert response.status_code == 303
    return response.headers["location"]


def sign_in(browser: TestClient, fake: FakeProvider, person: dict[str, Any]) -> httpx2.Response:
    return browser.get(fake.authorize(start(browser), person))


def assert_refused(browser: TestClient, response: httpx2.Response) -> None:
    assert response.status_code == 400
    assert "Sign in with Pocket ID" in response.text
    assert "tinkeeper_session" not in browser.cookies


def test_web_login(browser: TestClient, fake: FakeProvider) -> None:
    page = browser.get("/login")
    assert page.status_code == 200
    assert 'href="/login/start"' in page.text
    response = sign_in(browser, fake, ADA)
    assert (response.status_code, response.headers["location"]) == (303, "/")
    assert "tinkeeper_login" not in browser.cookies
    assert browser.get("/").status_code == 200
    # An administrator.
    assert browser.get("/settings").status_code == 200


def test_not_an_administrator(browser: TestClient, fake: FakeProvider) -> None:
    sign_in(browser, fake, BOB)
    assert browser.get("/").status_code == 200
    assert browser.get("/settings").status_code == 403


def test_rights_and_name_follow_the_provider(
    app: FastAPI, browser: TestClient, fake: FakeProvider
) -> None:
    sign_in(browser, fake, ADA)
    sign_in(browser, fake, ADA | {"name": "Ada L.", "groups": []})
    assert browser.get("/settings").status_code == 403
    with cast(Engine, app.state.engine).connect() as db:
        row = db.execute(select(users, identities).join_from(users, identities)).one()
        assert (row.name, row.is_admin, row.issuer, row.subject) == (
            "Ada L.",
            False,
            ISSUER,
            "ada-1",
        )


def test_app_login(browser: TestClient, fake: FakeProvider) -> None:
    first = browser.get("/login", params=APP)
    assert first.status_code == 303
    url = browser.get(first.headers["location"]).headers["location"]
    response = browser.get(fake.authorize(url, ADA))
    back = urlsplit(response.headers["location"])
    assert (back.scheme, back.netloc) == ("tinkeeper", "login")
    query = parse_qs(back.query)
    assert query["state"] == [APP["state"]]
    assert "tinkeeper_session" not in browser.cookies
    session = browser.post(
        "/api/v1/session", json={"code": query["code"][0], "code_verifier": VERIFIER}
    ).json()
    assert session["user"]["name"] == "Ada"


def test_groups_from_the_user_info(browser: TestClient, fake: FakeProvider) -> None:
    fake.userinfo = ADA
    sign_in(browser, fake, {"sub": "ada-1"})
    assert browser.get("/settings").status_code == 200


def test_user_info_about_someone_else(browser: TestClient, fake: FakeProvider) -> None:
    fake.userinfo = ADA
    assert_refused(browser, sign_in(browser, fake, {"sub": "bob-1"}))


@pytest.mark.parametrize(
    "change",
    [
        {"aud": "another-client"},
        {"iss": "https://evil.example.org"},
        {"exp": int(time()) - 3600},
        {"nonce": "another"},
        {"nonce": None},
        {"azp": "another-client"},
        {"sub": ""},
    ],
)
def test_bad_claims(browser: TestClient, fake: FakeProvider, change: dict[str, Any]) -> None:
    assert_refused(browser, sign_in(browser, fake, ADA | change))


def test_wrong_signature(browser: TestClient, fake: FakeProvider) -> None:
    fake.signs_with = generate_private_key(SECP256R1())
    assert_refused(browser, sign_in(browser, fake, ADA))


def test_new_key(browser: TestClient, fake: FakeProvider) -> None:
    sign_in(browser, fake, BOB)
    fake.key, fake.key_id = generate_private_key(SECP256R1()), "two"
    assert sign_in(browser, fake, ADA).status_code == 303
    assert browser.get("/settings").status_code == 200


def test_answer_belongs_to_another_login(browser: TestClient, fake: FakeProvider) -> None:
    old = fake.authorize(start(browser), ADA)
    start(browser)
    assert_refused(browser, browser.get(old))
    assert "/token" not in fake.requests


def test_answer_in_another_browser(app: FastAPI, browser: TestClient, fake: FakeProvider) -> None:
    link = fake.authorize(start(browser), ADA)
    with TestClient(app, follow_redirects=False) as other:
        assert_refused(other, other.get(link))


def test_answer_from_another_issuer(browser: TestClient, fake: FakeProvider) -> None:
    link = httpx2.URL(fake.authorize(start(browser), ADA))
    assert_refused(browser, browser.get(link.copy_set_param("iss", "https://evil.example.org")))


def test_answer_works_once(browser: TestClient, fake: FakeProvider) -> None:
    link = fake.authorize(start(browser), ADA)
    cookie = browser.cookies["tinkeeper_login"]
    assert browser.get(link).status_code == 303
    browser.cookies.clear()
    browser.cookies.set("tinkeeper_login", cookie)
    assert_refused(browser, browser.get(link))


def test_cancelled_in_the_app(browser: TestClient) -> None:
    start(browser, APP)
    response = browser.get("/login/callback", params={"error": "access_denied", "state": "x"})
    assert_refused(browser, response)
    assert "client=app" in response.text


def test_provider_is_down(browser: TestClient, fake: FakeProvider) -> None:
    fake.is_down = True
    response = browser.get("/login/start")
    assert response.status_code == 503
    assert "cannot be reached" in response.text
    fake.is_down = False
    assert sign_in(browser, fake, ADA).headers["location"] == "/"


def test_development_login_is_off(browser: TestClient) -> None:
    response = browser.post(
        "/login", data={"name": "Eve", "is_admin": "true"}, headers={"Origin": "http://testserver"}
    )
    assert response.status_code == 405
    assert "tinkeeper_session" not in browser.cookies


@pytest.mark.parametrize("value", ["", "x", "bnVsbA==", "e30=", "W10="])
def test_broken_cookie(value: str) -> None:
    assert LoginAttempt.from_cookie(value) is None


def test_cookie() -> None:
    attempt = LoginAttempt.new("s&t=a/t+e", CHALLENGE)
    assert LoginAttempt.from_cookie(attempt.to_cookie()) == attempt

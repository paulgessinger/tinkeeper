"""Signing in with an OpenID Connect provider such as Pocket ID: the authorization code flow."""

import hashlib
import hmac
import json
import logging
import secrets
import time
from base64 import urlsafe_b64decode, urlsafe_b64encode
from collections.abc import Generator
from contextlib import contextmanager
from dataclasses import asdict, dataclass
from threading import BoundedSemaphore, Lock
from typing import Annotated, Any, cast
from urllib.parse import quote_plus, urlencode

import httpx2
import jwt
from fastapi import Depends, Request

from tinkeeper.auth import Identity
from tinkeeper.config import Settings
from tinkeeper.errors import ErrorCode, TinkeeperError

SCOPES = "openid profile groups"
# Symmetric ones and "none" are left out on purpose: they would let others make tokens.
ALGORITHMS = ["RS256", "PS256", "ES256", "ES384", "EdDSA"]
METADATA_LIFETIME = 3600
RETRY_AFTER = 30
LEEWAY = 60

log = logging.getLogger("uvicorn.error")


@dataclass(frozen=True)
class LoginAttempt:
    """Remembered while someone is at the provider, in their browser's cookie."""

    state: str
    nonce: str
    verifier: str
    app_state: str | None = None
    """Passed on from the app. None for the web interface."""
    app_challenge: str | None = None
    connects: str | None = None
    """The id of the user who connects an account, instead of signing in."""

    @staticmethod
    def new(
        app_state: str | None = None,
        app_challenge: str | None = None,
        connects: str | None = None,
    ) -> LoginAttempt:
        return LoginAttempt(
            secrets.token_urlsafe(32),
            secrets.token_urlsafe(32),
            secrets.token_urlsafe(48),
            app_state,
            app_challenge,
            connects,
        )

    def to_cookie(self) -> str:
        return urlsafe_b64encode(json.dumps(asdict(self)).encode()).decode()

    @staticmethod
    def from_cookie(value: str) -> LoginAttempt | None:
        try:
            attempt = LoginAttempt(**json.loads(urlsafe_b64decode(value)))
        except ValueError, TypeError:
            return None
        required = (attempt.state, attempt.nonce, attempt.verifier)
        optional = (attempt.app_state, attempt.app_challenge, attempt.connects)
        valid = all(isinstance(v, str) and v for v in cast(tuple[object, ...], required)) and all(
            v is None or isinstance(v, str) for v in cast(tuple[object, ...], optional)
        )
        return attempt if valid else None


class Provider:
    """Shared by all requests. What the provider says about itself is asked for once an hour."""

    def __init__(self, settings: Settings, transport: httpx2.BaseTransport | None = None) -> None:
        assert settings.oidc_issuer and settings.oidc_client_id and settings.oidc_client_secret
        self.issuer = settings.oidc_issuer.rstrip("/")
        self._client_id = settings.oidc_client_id
        self._client_secret = settings.oidc_client_secret
        self._admin_groups = settings.oidc_admin_groups
        self._http = httpx2.Client(transport=transport, timeout=httpx2.Timeout(10, connect=5))
        self._lock = Lock()
        self._metadata: dict[str, Any] = {}
        self._keys: dict[str, Any] = {}
        self._loaded_at = 0.0
        # The provider can be out of reach. Waiting for it must not use up the threads that
        # everybody else needs.
        self._slots = BoundedSemaphore(2)
        self._down_until = 0.0

    @contextmanager
    def _slot(self) -> Generator[None]:
        if time.monotonic() < self._down_until:
            raise _failed("the provider could not be reached a moment ago")
        if not self._slots.acquire(blocking=False):
            raise _failed("too many people are signing in at the same time")
        try:
            yield
        finally:
            self._slots.release()

    def login_url(self, attempt: LoginAttempt, redirect_uri: str) -> str:
        digest = hashlib.sha256(attempt.verifier.encode()).digest()
        query = urlencode(
            {
                "response_type": "code",
                "client_id": self._client_id,
                "redirect_uri": redirect_uri,
                "scope": SCOPES,
                "state": attempt.state,
                "nonce": attempt.nonce,
                "code_challenge": urlsafe_b64encode(digest).rstrip(b"=").decode(),
                "code_challenge_method": "S256",
            }
        )
        with self._slot():
            endpoint = self._endpoint("authorization_endpoint")
        return f"{endpoint}{'&' if '?' in endpoint else '?'}{query}"

    def finish(
        self, attempt: LoginAttempt, state: str, code: str, issuer: str | None, redirect_uri: str
    ) -> Identity:
        """Who signed in, from what the provider sent back through the browser."""
        if not hmac.compare_digest(attempt.state.encode(), state.encode()):
            raise _failed("the state does not match")
        if issuer is not None and issuer.rstrip("/") != self.issuer:
            raise _failed("the answer is from another issuer")
        with self._slot():
            return self._identify(attempt, code, redirect_uri)

    def _identify(self, attempt: LoginAttempt, code: str, redirect_uri: str) -> Identity:
        tokens = self._ask(
            "POST",
            self._endpoint("token_endpoint"),
            data={
                "grant_type": "authorization_code",
                "code": code,
                "redirect_uri": redirect_uri,
                "code_verifier": attempt.verifier,
            },
            auth=(
                quote_plus(self._client_id),
                quote_plus(self._client_secret.get_secret_value()),
            ),
        )
        claims = self._verify(tokens.get("id_token"), attempt.nonce)
        subject = claims["sub"]
        if "groups" not in claims or not _name(claims):
            # Providers may leave these out of the token.
            access_token = tokens.get("access_token")
            if isinstance(access_token, str) and self._load().get("userinfo_endpoint"):
                more = self._ask(
                    "GET",
                    self._endpoint("userinfo_endpoint"),
                    headers={"Authorization": f"Bearer {access_token}"},
                )
                if more.get("sub") != subject:
                    raise _failed("the user info is about someone else")
                claims = more | claims
        found = claims.get("groups")
        groups = (
            {g for g in cast(list[object], found) if isinstance(g, str)}
            if isinstance(found, list)
            else set[str]()
        )
        return Identity(
            self.issuer, subject, _name(claims) or "Unnamed", bool(groups & self._admin_groups)
        )

    def _verify(self, token: object, nonce: str) -> dict[str, Any]:
        if not isinstance(token, str):
            raise _failed("there is no ID token")
        try:
            key = self._key(jwt.get_unverified_header(token).get("kid"))
            claims = jwt.decode(
                token,
                key,
                algorithms=ALGORITHMS,
                audience=self._client_id,
                issuer=self._load()["issuer"],
                leeway=LEEWAY,
                options={"require": ["exp", "iat", "iss", "aud", "sub"]},
            )
        except jwt.PyJWTError as error:
            raise _failed(f"the ID token is not valid: {error}") from error
        got = claims.get("nonce")
        if not isinstance(got, str) or not hmac.compare_digest(got.encode(), nonce.encode()):
            raise _failed("the nonce does not match")
        if claims.get("azp", self._client_id) != self._client_id:
            raise _failed("the ID token is for another client")
        if not claims["sub"]:
            raise _failed("the subject is empty")
        return claims

    # What the provider says about itself

    def _endpoint(self, name: str) -> str:
        url = self._load().get(name)
        if not isinstance(url, str) or not url.startswith(("https://", "http://")):
            raise _failed(f"the provider has no {name}")
        return url

    def _load(self, fresh: bool = False) -> dict[str, Any]:
        with self._lock:
            age = time.monotonic() - self._loaded_at
            if not self._metadata or fresh or age > METADATA_LIFETIME:
                metadata = self._ask("GET", f"{self.issuer}/.well-known/openid-configuration")
                if str(metadata.get("issuer", "")).rstrip("/") != self.issuer:
                    raise _failed(
                        "the provider calls itself something else than the issuer setting"
                    )
                keys = self._ask("GET", str(metadata.get("jwks_uri")))
                self._keys = _parse_keys(keys)
                self._metadata = metadata
                self._loaded_at = time.monotonic()
            return self._metadata

    def _key(self, key_id: object) -> Any:
        self._load()
        if key_id not in self._keys:
            # The provider may have changed its keys.
            self._load(fresh=True)
        if key_id in self._keys:
            return self._keys[cast(str, key_id)]
        raise _failed("the ID token is signed with an unknown key")

    def _ask(self, method: str, url: str, **options: Any) -> dict[str, Any]:
        try:
            response = self._http.request(method, url, **options)
            body: object = response.json()
        except httpx2.TransportError as error:
            self._down_until = time.monotonic() + RETRY_AFTER
            raise _failed(f"{url} cannot be reached: {error!r}") from error
        except (httpx2.HTTPError, httpx2.InvalidURL, ValueError) as error:
            raise _failed(f"{url} gave no usable answer: {error!r}") from error
        if response.status_code != 200 or not isinstance(body, dict):
            reason = cast(dict[str, object], body).get("error") if isinstance(body, dict) else None
            raise _failed(f"{url} answered {response.status_code} {reason or ''}")
        return cast(dict[str, Any], body)


def get_provider(request: Request) -> Provider | None:
    return cast(Provider | None, request.app.state.oidc)


type Oidc = Annotated[Provider | None, Depends(get_provider)]


def _parse_keys(keys: dict[str, Any]) -> dict[str, Any]:
    found: dict[str, Any] = {}
    listed = keys.get("keys")
    for key in cast(list[Any], listed) if isinstance(listed, list) else []:
        try:
            parsed = jwt.PyJWK(key)
        except jwt.PyJWTError, TypeError, AttributeError:
            continue  # Kinds that are not supported, such as ML-DSA.
        if parsed.key_id is not None:
            found[parsed.key_id] = parsed
    return found


def _name(claims: dict[str, Any]) -> str | None:
    for claim in ("name", "display_name", "preferred_username"):
        value = claims.get(claim)
        if isinstance(value, str) and value.strip():
            return value.strip()[:200]
    return None


def _failed(reason: str) -> TinkeeperError:
    """The reason is for the log. Whoever signs in cannot do anything about it."""
    log.warning("Signing in failed: %s", reason)
    return TinkeeperError(ErrorCode.LOGIN_FAILED, "Signing in did not work, please try again")

"""Users, sessions and the one-time codes that the app exchanges for a session."""

import hashlib
import sqlite3
from dataclasses import dataclass
from typing import Annotated, Literal

from fastapi import Depends, Request
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer

from tinkeeper.clock import now
from tinkeeper.deps import Db
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.models import LoginExchange, Session, User

SESSION_COOKIE = "tinkeeper_session"

_bearer = HTTPBearer(auto_error=False)


@dataclass(frozen=True)
class SignedIn:
    user: User
    kind: Literal["web", "app"]


def hash_secret(secret: str) -> str:
    """Tokens and codes are long and random, so a plain hash is enough to store them."""
    return hashlib.sha256(secret.encode()).hexdigest()


def find_session(db: sqlite3.Connection, token: str, kind: Literal["web", "app"]) -> SignedIn:
    row = db.execute(
        """SELECT u.id, u.name, u.is_admin FROM sessions s JOIN users u ON u.id = s.user_id
           WHERE s.token_hash = ? AND s.kind = ? AND s.expires_at > ?""",
        (hash_secret(token), kind, now().isoformat()),
    ).fetchone()
    if row is None:
        raise TinkeeperError(ErrorCode.NOT_SIGNED_IN, "Sign in to continue")
    return SignedIn(User(id=row["id"], name=row["name"], is_admin=bool(row["is_admin"])), kind)


def bearer_token(
    credentials: Annotated[HTTPAuthorizationCredentials | None, Depends(_bearer)],
) -> str:
    if credentials is None:
        raise TinkeeperError(ErrorCode.NOT_SIGNED_IN, "Sign in to continue")
    return credentials.credentials


type BearerToken = Annotated[str, Depends(bearer_token)]


def api_session(db: Db, token: BearerToken) -> SignedIn:
    """The API takes app sessions only. Accepting the web cookie would invite forged requests."""
    return find_session(db, token, "app")


def web_session(request: Request, db: Db) -> SignedIn:
    return find_session(db, request.cookies.get(SESSION_COOKIE, ""), "web")


def web_admin(session: Annotated[SignedIn, Depends(web_session)]) -> SignedIn:
    if not session.user.is_admin:
        raise TinkeeperError(ErrorCode.NOT_ADMIN, "Only administrators can do this")
    return session


type ApiSession = Annotated[SignedIn, Depends(api_session)]
type WebSession = Annotated[SignedIn, Depends(web_session)]
type WebAdmin = Annotated[SignedIn, Depends(web_admin)]


def exchange(db: sqlite3.Connection, request: LoginExchange) -> Session:
    raise NotImplementedError


def sign_out(db: sqlite3.Connection, token: str) -> None:
    raise NotImplementedError

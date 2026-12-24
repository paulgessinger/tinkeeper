"""Users, sessions and the one-time codes that the app exchanges for a session."""

import hashlib
import hmac
import secrets
from base64 import urlsafe_b64encode
from dataclasses import dataclass
from datetime import datetime, timedelta
from typing import Annotated, Literal
from uuid import UUID, uuid4

from fastapi import Depends, Request
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from sqlalchemy import Connection, delete, insert, select, update

from tinkeeper.clock import now
from tinkeeper.db import transaction
from tinkeeper.deps import Db
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.households import create_household
from tinkeeper.models import LoginExchange, Session, User
from tinkeeper.rules import touch
from tinkeeper.schema import (
    ALL_HOUSEHOLDS,
    dev_users,
    households,
    in_household,
    invites,
    login_codes,
    one,
    sessions,
    users,
)

SESSION_COOKIE = "tinkeeper_session"
CODE_LIFETIME = timedelta(seconds=60)
RECENT = timedelta(minutes=10)
"""How long after signing in people can do what a stolen session must not be enough for."""

_bearer = HTTPBearer(auto_error=False)


@dataclass(frozen=True)
class SignedIn:
    user: User
    household_id: UUID
    kind: Literal["web", "app"]
    session_id: UUID
    started_at: datetime
    is_server_admin: bool = False
    """Only on the web. The app never has these rights."""

    @property
    def is_recent(self) -> bool:
        """Every web session starts with a passkey, or with the development login."""
        return self.kind == "web" and now() - self.started_at < RECENT


class ConfirmNeeded(Exception):
    """The right person, who has to use their passkey again first."""

    def __init__(self, then: str) -> None:
        super().__init__(then)
        self.then = then
        """Where to go afterwards, see ``AFTER_CONFIRMING``."""


def hash_secret(secret: str) -> str:
    """Tokens and codes are long and random, so a plain hash is enough to store them."""
    return hashlib.sha256(secret.encode()).hexdigest()


def find_session(db: Connection, token: str, kind: Literal["web", "app"]) -> SignedIn:
    row = db.execute(
        select(
            users,
            sessions.c.id.label("session_id"),
            sessions.c.created_at.label("started_at"),
        )
        .join_from(sessions, users)
        .where(
            sessions.c.token_hash == hash_secret(token),
            sessions.c.kind == kind,
            sessions.c.expires_at > now(),
            users.c.removed_at.is_(None),
        )
        .execution_options(**ALL_HOUSEHOLDS)
    ).one_or_none()
    if row is None:
        raise TinkeeperError(ErrorCode.NOT_SIGNED_IN, "Sign in to continue")
    user = User(id=row.id, name=row.name, is_admin=row.is_admin)
    is_server_admin = kind == "web" and row.is_server_admin
    return SignedIn(user, row.household_id, kind, row.session_id, row.started_at, is_server_admin)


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


def server_admin(session: Annotated[SignedIn, Depends(web_session)]) -> SignedIn:
    if not session.is_server_admin:
        message = "Only the administrator of the server can do this"
        raise TinkeeperError(ErrorCode.NOT_ADMIN, message)
    return _recent(session, "server")


def _recent(session: SignedIn, then: str) -> SignedIn:
    """Whoever has a stolen session must not be able to make their access last."""
    if not session.is_recent:
        raise ConfirmNeeded(then)
    return session


def recent_session(session: Annotated[SignedIn, Depends(web_session)]) -> SignedIn:
    return _recent(session, "account")


def recent_admin(session: Annotated[SignedIn, Depends(web_admin)]) -> SignedIn:
    return _recent(session, "settings")


type ApiSession = Annotated[SignedIn, Depends(api_session)]
type WebSession = Annotated[SignedIn, Depends(web_session)]
type WebAdmin = Annotated[SignedIn, Depends(web_admin)]
"""An administrator of the household."""
type RecentSession = Annotated[SignedIn, Depends(recent_session)]
type RecentAdmin = Annotated[SignedIn, Depends(recent_admin)]
"""For whatever decides who has access."""
type ServerAdmin = Annotated[SignedIn, Depends(server_admin)]
"""The only one who may name another household in a request."""


def start_app_login(db: Connection, user_id: UUID, code_challenge: str) -> str:
    """Return the one-time code that the app exchanges for a session."""
    code = secrets.token_urlsafe(32)
    with transaction(db):
        _delete_expired(db)
        db.execute(
            insert(login_codes).values(
                code_hash=hash_secret(code),
                user_id=user_id,
                code_challenge=code_challenge,
                expires_at=now() + CODE_LIFETIME,
            )
        )
    return code


def start_web_session(db: Connection, user_id: UUID, lifetime: timedelta) -> str:
    """Return the token for the cookie."""
    with transaction(db):
        _delete_expired(db)
        token, _ = create_session(db, user_id, "web", lifetime)
    return token


def exchange(db: Connection, request: LoginExchange, lifetime: timedelta) -> Session:
    code_hash = hash_secret(request.code)
    digest = hashlib.sha256(request.code_verifier.encode()).digest()
    challenge = urlsafe_b64encode(digest).rstrip(b"=").decode()
    session: Session | None = None
    with transaction(db):
        _delete_expired(db)
        row = db.execute(
            select(users, login_codes.c.code_challenge)
            .join_from(login_codes, users)
            .where(login_codes.c.code_hash == code_hash)
            .execution_options(**ALL_HOUSEHOLDS)
        ).one_or_none()
        # Whoever deletes the code has used it, also if the verifier is wrong.
        used = db.execute(delete(login_codes).where(login_codes.c.code_hash == code_hash))
        if (
            row is not None
            and used.rowcount == 1
            and hmac.compare_digest(row.code_challenge.encode(), challenge.encode())
        ):
            token, expires_at = create_session(db, row.id, "app", lifetime)
            user = User(id=row.id, name=row.name, is_admin=row.is_admin)
            session = Session(token=token, expires_at=expires_at, user=user)
    # Raised out here, because an error inside would bring the code back.
    if session is None:
        raise TinkeeperError(ErrorCode.LOGIN_FAILED, "Signing in did not work, please try again")
    return session


def sign_out(db: Connection, token: str) -> None:
    with transaction(db):
        db.execute(delete(sessions).where(sessions.c.token_hash == hash_secret(token)))


def create_session(
    db: Connection, user_id: UUID, kind: Literal["web", "app"], lifetime: timedelta
) -> tuple[str, datetime]:
    """Return the token and when it expires. Within the caller's transaction."""
    token = secrets.token_urlsafe(32)
    created_at = now()
    db.execute(
        insert(sessions).values(
            token_hash=hash_secret(token),
            id=uuid4(),
            user_id=user_id,
            kind=kind,
            created_at=created_at,
            expires_at=created_at + lifetime,
        )
    )
    return token, created_at + lifetime


def dev_user(
    db: Connection, name: str, household: str, *, is_admin: bool, is_server_admin: bool = False
) -> UUID:
    """The development login takes everybody's word for who they are. Both are created."""
    roles = {"is_admin": is_admin, "is_server_admin": is_server_admin}
    with transaction(db):
        found = db.execute(select(households).order_by(households.c.created_at, households.c.id))
        wanted = household.casefold()
        household_id = next((row.id for row in found if row.name.casefold() == wanted), None)
        if household_id is None:
            household_id = create_household(db, household)
        this = in_household(dev_users, household_id) & (dev_users.c.name_key == name.casefold())
        user_id = db.scalar(select(dev_users.c.user_id).where(this))
        if user_id is not None:
            who = one(users, household_id, user_id)
            number = touch(db, household_id)
            db.execute(update(users).where(who).values(name=name, changed=number, **roles))
            return user_id
        user_id = uuid4()
        here = {"household_id": household_id}
        number = touch(db, household_id)
        new = here | roles | {"id": user_id, "name": name, "changed": number}
        db.execute(insert(users).values(**new, created_at=now()))
        db.execute(insert(dev_users).values(**here, name_key=name.casefold(), user_id=user_id))
        return user_id


@dataclass(frozen=True)
class StoredSession:
    id: UUID
    kind: Literal["web", "app"]
    created_at: datetime
    expires_at: datetime


def list_sessions(db: Connection, user_id: UUID) -> list[StoredSession]:
    """Those that still work, newest first."""
    rows = db.execute(
        select(sessions)
        .where(sessions.c.user_id == user_id, sessions.c.expires_at > now())
        .order_by(sessions.c.created_at.desc(), sessions.c.id)
    )
    return [StoredSession(row.id, row.kind, row.created_at, row.expires_at) for row in rows]


def end_session(db: Connection, user_id: UUID, session_id: UUID) -> None:
    own = (sessions.c.user_id == user_id) & (sessions.c.id == session_id)
    with transaction(db):
        if db.execute(delete(sessions).where(own)).rowcount != 1:
            raise TinkeeperError(ErrorCode.NOT_FOUND, "This session has ended already")


def rename_user(db: Connection, household_id: UUID, user_id: UUID, name: str) -> None:
    with transaction(db):
        renamed = update(users).where(one(users, household_id, user_id))
        db.execute(renamed.values(name=name, changed=touch(db, household_id)))


def end_dev_sessions(db: Connection) -> None:
    """They were made without a password, so they must end with the development login.

    So must the links that somebody made during it, and the rights on the server.
    """
    those = select(dev_users.c.user_id)
    with transaction(db):
        for statement in (
            delete(invites).where(invites.c.created_by.in_(those)),
            delete(sessions).where(sessions.c.user_id.in_(those)),
            delete(login_codes).where(login_codes.c.user_id.in_(those)),
            update(users).where(users.c.id.in_(those)).values(is_server_admin=False),
        ):
            db.execute(statement.execution_options(**ALL_HOUSEHOLDS))


def _delete_expired(db: Connection) -> None:
    for table in (sessions, login_codes):
        db.execute(delete(table).where(table.c.expires_at <= now()))

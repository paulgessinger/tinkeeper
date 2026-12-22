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
from sqlalchemy.exc import IntegrityError

from tinkeeper.clock import now
from tinkeeper.db import transaction
from tinkeeper.deps import Db
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.households import create_household
from tinkeeper.models import LoginExchange, Session, User
from tinkeeper.schema import (
    ALL_HOUSEHOLDS,
    households,
    identities,
    invites,
    login_codes,
    one,
    sessions,
    users,
)

SESSION_COOKIE = "tinkeeper_session"
DEV_ISSUER = "dev"
CODE_LIFETIME = timedelta(seconds=60)

_bearer = HTTPBearer(auto_error=False)


@dataclass(frozen=True)
class SignedIn:
    user: User
    household_id: UUID
    kind: Literal["web", "app"]
    session_id: UUID
    is_server_admin: bool = False
    """Only on the web, and only after signing in with OIDC."""


@dataclass(frozen=True)
class Identity:
    """What a login method says about someone. Issuer and subject never change."""

    issuer: str
    subject: str
    name: str
    is_server_admin: bool


def hash_secret(secret: str) -> str:
    """Tokens and codes are long and random, so a plain hash is enough to store them."""
    return hashlib.sha256(secret.encode()).hexdigest()


def find_session(db: Connection, token: str, kind: Literal["web", "app"]) -> SignedIn:
    row = db.execute(
        select(users, sessions.c.id.label("session_id"), sessions.c.is_server_admin)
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
    return SignedIn(user, row.household_id, kind, row.session_id, is_server_admin)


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
    return session


type ApiSession = Annotated[SignedIn, Depends(api_session)]
type WebSession = Annotated[SignedIn, Depends(web_session)]
type WebAdmin = Annotated[SignedIn, Depends(web_admin)]
"""An administrator of the household."""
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


def start_web_session(
    db: Connection, user_id: UUID, lifetime: timedelta, *, is_server_admin: bool = False
) -> str:
    """Return the token for the cookie."""
    with transaction(db):
        _delete_expired(db)
        token, _ = create_session(db, user_id, "web", lifetime, is_server_admin)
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
    db: Connection,
    user_id: UUID,
    kind: Literal["web", "app"],
    lifetime: timedelta,
    is_server_admin: bool = False,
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
            is_server_admin=is_server_admin,
            created_at=created_at,
            expires_at=created_at + lifetime,
        )
    )
    return token, created_at + lifetime


def oidc_user(db: Connection, identity: Identity) -> UUID:
    """Only for server administrators.

    On an empty server this creates the first household. Otherwise the identity has to be
    connected to a user already, whose name and role in the household stay as they are.
    """
    if not identity.is_server_admin:
        message = "Only the administrator of the server can sign in this way."
        raise TinkeeperError(ErrorCode.LOGIN_FAILED, message)
    with transaction(db):
        user_id = _find_identity(db, identity.issuer, identity.subject)
        if user_id is not None:
            return user_id
        if db.execute(select(households.c.id).limit(1)).first() is not None:
            message = (
                "This account is not connected to anyone here. "
                "Sign in with a passkey and connect it on your account page."
            )
            raise TinkeeperError(ErrorCode.LOGIN_FAILED, message)
        household_id = create_household(db, "Home")
        return _create_user(db, identity, household_id, is_admin=True)


def connect_identity(db: Connection, user_id: UUID, identity: Identity) -> None:
    """Let a user sign in as server administrator from now on."""
    if not identity.is_server_admin:
        message = "This account is not an administrator of the server."
        raise TinkeeperError(ErrorCode.LOGIN_FAILED, message)
    with transaction(db):
        if _find_identity(db, identity.issuer, identity.subject) is not None:
            message = "This account is connected to someone already."
            raise TinkeeperError(ErrorCode.LOGIN_FAILED, message)
        _connect(db, identity.issuer, identity.subject, user_id)


def is_connected(db: Connection, user_id: UUID, issuer: str) -> bool:
    of_user = (identities.c.user_id == user_id) & (identities.c.issuer == issuer)
    return db.execute(select(identities.c.user_id).where(of_user)).first() is not None


def dev_user(db: Connection, name: str, household: str, *, is_admin: bool) -> UUID:
    """The development login takes everybody's word for who they are. Both are created."""
    with transaction(db):
        found = db.execute(select(households).order_by(households.c.created_at, households.c.id))
        wanted = household.casefold()
        household_id = next((row.id for row in found if row.name.casefold() == wanted), None)
        if household_id is None:
            household_id = create_household(db, household)
        subject = f"{household_id}/{name.casefold()}"
        user_id = _find_identity(db, DEV_ISSUER, subject)
        if user_id is None:
            identity = Identity(DEV_ISSUER, subject, name, is_server_admin=False)
            return _create_user(db, identity, household_id, is_admin=is_admin)
        db.execute(
            update(users)
            .where(one(users, household_id, user_id))
            .values(name=name, is_admin=is_admin)
        )
        return user_id


def _find_identity(db: Connection, issuer: str, subject: str) -> UUID | None:
    return db.execute(
        select(identities.c.user_id).where(
            identities.c.issuer == issuer, identities.c.subject == subject
        )
    ).scalar_one_or_none()


def _create_user(db: Connection, identity: Identity, household_id: UUID, *, is_admin: bool) -> UUID:
    user_id = uuid4()
    db.execute(
        insert(users).values(
            id=user_id,
            household_id=household_id,
            name=identity.name,
            is_admin=is_admin,
            created_at=now(),
        )
    )
    _connect(db, identity.issuer, identity.subject, user_id)
    return user_id


def _connect(db: Connection, issuer: str, subject: str, user_id: UUID) -> None:
    try:
        with db.begin_nested():
            db.execute(insert(identities).values(issuer=issuer, subject=subject, user_id=user_id))
    except IntegrityError:
        # The same person may have signed in twice at the same time.
        message = "Signing in did not work, please try again"
        raise TinkeeperError(ErrorCode.LOGIN_FAILED, message) from None


@dataclass(frozen=True)
class StoredSession:
    id: UUID
    kind: Literal["web", "app"]
    is_server_admin: bool
    created_at: datetime
    expires_at: datetime


def list_sessions(db: Connection, user_id: UUID) -> list[StoredSession]:
    """Those that still work, newest first."""
    rows = db.execute(
        select(sessions)
        .where(sessions.c.user_id == user_id, sessions.c.expires_at > now())
        .order_by(sessions.c.created_at.desc(), sessions.c.id)
    )
    return [
        StoredSession(row.id, row.kind, row.is_server_admin, row.created_at, row.expires_at)
        for row in rows
    ]


def end_session(db: Connection, user_id: UUID, session_id: UUID) -> None:
    own = (sessions.c.user_id == user_id) & (sessions.c.id == session_id)
    with transaction(db):
        if db.execute(delete(sessions).where(own)).rowcount != 1:
            raise TinkeeperError(ErrorCode.NOT_FOUND, "This session has ended already")


def rename_user(db: Connection, household_id: UUID, user_id: UUID, name: str) -> None:
    with transaction(db):
        db.execute(update(users).where(one(users, household_id, user_id)).values(name=name))


def end_dev_sessions(db: Connection) -> None:
    """They were made without a password, so they must end with the development login.

    So must the links that somebody made during it.
    """
    dev_users = select(identities.c.user_id).where(identities.c.issuer == DEV_ISSUER)
    with transaction(db):
        db.execute(
            delete(invites)
            .where(invites.c.created_by.in_(dev_users))
            .execution_options(**ALL_HOUSEHOLDS)
        )
        for table in (sessions, login_codes):
            db.execute(delete(table).where(table.c.user_id.in_(dev_users)))


def _delete_expired(db: Connection) -> None:
    for table in (sessions, login_codes):
        db.execute(delete(table).where(table.c.expires_at <= now()))

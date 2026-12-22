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
    login_codes,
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


@dataclass(frozen=True)
class Identity:
    """What a login method says about someone. Issuer and subject never change."""

    issuer: str
    subject: str
    name: str
    is_admin: bool


def hash_secret(secret: str) -> str:
    """Tokens and codes are long and random, so a plain hash is enough to store them."""
    return hashlib.sha256(secret.encode()).hexdigest()


def find_session(db: Connection, token: str, kind: Literal["web", "app"]) -> SignedIn:
    row = db.execute(
        select(users)
        .join_from(sessions, users)
        .where(
            sessions.c.token_hash == hash_secret(token),
            sessions.c.kind == kind,
            sessions.c.expires_at > now(),
        )
        .execution_options(**ALL_HOUSEHOLDS)
    ).one_or_none()
    if row is None:
        raise TinkeeperError(ErrorCode.NOT_SIGNED_IN, "Sign in to continue")
    user = User(id=row.id, name=row.name, is_admin=row.is_admin)
    return SignedIn(user, row.household_id, kind)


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
        token, _ = _create_session(db, user_id, "web", lifetime)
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
            token, expires_at = _create_session(db, row.id, "app", lifetime)
            user = User(id=row.id, name=row.name, is_admin=row.is_admin)
            session = Session(token=token, expires_at=expires_at, user=user)
    # Raised out here, because an error inside would bring the code back.
    if session is None:
        raise TinkeeperError(ErrorCode.LOGIN_FAILED, "Signing in did not work, please try again")
    return session


def sign_out(db: Connection, token: str) -> None:
    with transaction(db):
        db.execute(delete(sessions).where(sessions.c.token_hash == hash_secret(token)))


def _create_session(
    db: Connection, user_id: UUID, kind: Literal["web", "app"], lifetime: timedelta
) -> tuple[str, datetime]:
    token = secrets.token_urlsafe(32)
    created_at = now()
    db.execute(
        insert(sessions).values(
            token_hash=hash_secret(token),
            user_id=user_id,
            kind=kind,
            created_at=created_at,
            expires_at=created_at + lifetime,
        )
    )
    return token, created_at + lifetime


def oidc_user(db: Connection, identity: Identity) -> UUID:
    """Create the user at the first login. Later ones update the name and the rights."""
    with transaction(db):
        household_id = db.scalar(
            select(households.c.id).order_by(households.c.created_at, households.c.id).limit(1)
        )
        if household_id is None:
            household_id = create_household(db, "Home")
        return _update_user(db, identity, household_id)


def dev_user(db: Connection, name: str, household: str, *, is_admin: bool) -> UUID:
    """The development login takes everybody's word for who they are. Both are created."""
    with transaction(db):
        found = db.execute(select(households).order_by(households.c.created_at, households.c.id))
        wanted = household.casefold()
        household_id = next((row.id for row in found if row.name.casefold() == wanted), None)
        if household_id is None:
            household_id = create_household(db, household)
        subject = f"{household_id}/{name.casefold()}"
        return _update_user(db, Identity(DEV_ISSUER, subject, name, is_admin), household_id)


def _update_user(db: Connection, identity: Identity, household_id: UUID) -> UUID:
    """Create the user in this household, or change the name and the rights of a known one."""

    def find() -> UUID | None:
        return db.execute(
            select(identities.c.user_id).where(
                identities.c.issuer == identity.issuer, identities.c.subject == identity.subject
            )
        ).scalar_one_or_none()

    values = {"name": identity.name, "is_admin": identity.is_admin}
    user_id = find()
    if user_id is None:
        new_id = uuid4()
        try:
            with db.begin_nested():
                db.execute(
                    insert(users).values(
                        id=new_id, household_id=household_id, created_at=now(), **values
                    )
                )
                db.execute(
                    insert(identities).values(
                        issuer=identity.issuer, subject=identity.subject, user_id=new_id
                    )
                )
            return new_id
        except IntegrityError:
            # The same person may have signed in twice at the same time.
            user_id = find()
            if user_id is None:
                raise
    db.execute(
        update(users)
        .where(users.c.id == user_id)
        .values(**values)
        .execution_options(**ALL_HOUSEHOLDS)
    )
    return user_id


def end_dev_sessions(db: Connection) -> None:
    """They were made without a password, so they must end with the development login."""
    dev_users = select(identities.c.user_id).where(identities.c.issuer == DEV_ISSUER)
    with transaction(db):
        for table in (sessions, login_codes):
            db.execute(delete(table).where(table.c.user_id.in_(dev_users)))


def _delete_expired(db: Connection) -> None:
    for table in (sessions, login_codes):
        db.execute(delete(table).where(table.c.expires_at <= now()))

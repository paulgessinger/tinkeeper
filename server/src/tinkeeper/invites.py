"""Links that work once: to set up the server, to a new household, to join one, or to get back in.

The database only has a hash of what is in the link, so a link is shown once, when it is made.
"""

import secrets
from dataclasses import dataclass, replace
from datetime import datetime, timedelta
from enum import StrEnum
from uuid import UUID, uuid4

from sqlalchemy import Connection, delete, insert, select

from tinkeeper import admin, passkeys
from tinkeeper.auth import hash_secret
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import transaction
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.households import check_admin, create_household
from tinkeeper.models import User
from tinkeeper.passkeys import NewPasskey
from tinkeeper.rules import touch
from tinkeeper.schema import ALL_HOUSEHOLDS, households, in_household, invites, one, users


class InviteKind(StrEnum):
    SETUP = "setup"
    """A new household whose first person administers the server."""
    HOUSEHOLD = "household"
    JOIN = "join"
    RECOVERY = "recovery"


LIFETIMES = {
    InviteKind.SETUP: timedelta(hours=24),
    InviteKind.HOUSEHOLD: timedelta(days=7),
    InviteKind.JOIN: timedelta(days=7),
    InviteKind.RECOVERY: timedelta(hours=24),
}


@dataclass(frozen=True)
class OpenedInvite:
    """What the one who opens the link gets to see."""

    id: UUID
    kind: InviteKind
    household_id: UUID | None
    household: str | None
    user: User | None
    """Who gets back in."""
    created_by: UUID | None

    @property
    def starts_household(self) -> bool:
        return self.kind in (InviteKind.SETUP, InviteKind.HOUSEHOLD)


@dataclass(frozen=True)
class OpenInvite:
    """A link that was not used yet, for the list of those."""

    id: UUID
    kind: InviteKind
    user_name: str | None
    created_at: datetime
    expires_at: datetime


@dataclass(frozen=True)
class Creator:
    """Who makes a link. None instead of this is the command line."""

    user: User
    as_server_admin: bool = False


def set_up(db: Connection, settings: Settings) -> str:
    """For the first administrator of the server. Only on the command line."""
    return _create(db, settings, InviteKind.SETUP, None)


def invite_to_new_household(db: Connection, settings: Settings, creator: Creator | None) -> str:
    return _create(db, settings, InviteKind.HOUSEHOLD, creator)


def invite_to_join(
    db: Connection, settings: Settings, household_id: UUID, creator: Creator | None
) -> str:
    return _create(db, settings, InviteKind.JOIN, creator, household_id)


def recover(
    db: Connection, settings: Settings, household_id: UUID, user_id: UUID, creator: Creator | None
) -> str:
    return _create(db, settings, InviteKind.RECOVERY, creator, household_id, user_id)


def _create(
    db: Connection,
    settings: Settings,
    kind: InviteKind,
    creator: Creator | None,
    household_id: UUID | None = None,
    user_id: UUID | None = None,
) -> str:
    """Return the link."""
    if settings.public_url is None:
        message = "Links need the public address of this server (TINKEEPER_PUBLIC_URL)"
        raise TinkeeperError(ErrorCode.INVALID_REQUEST, message)
    token = secrets.token_urlsafe(32)
    created_at = now()
    with transaction(db):
        _delete_expired(db)
        if creator is not None:
            _check_creator(db, creator, household_id)
        if kind == InviteKind.SETUP:
            if admin.has_server_admin(db):
                message = "This server has an administrator already. See `tinkeeper server-admin`."
                raise TinkeeperError(ErrorCode.INVALID_REQUEST, message)
            # Only the latest one works.
            earlier = delete(invites).where(invites.c.kind == InviteKind.SETUP)
            db.execute(earlier.execution_options(**ALL_HOUSEHOLDS))
        elif household_id is not None and user_id is not None:
            there = one(users, household_id, user_id) & users.c.removed_at.is_(None)
            user = db.execute(select(users).where(there).with_for_update()).first()
            if user is None:
                raise TinkeeperError(ErrorCode.NOT_FOUND, "This user does not exist")
            if user.is_server_admin and creator is not None:
                # Whoever makes this link could use it, and get all rights on the server.
                message = "For an administrator of the server, this needs a command on the server."
                raise TinkeeperError(ErrorCode.INVALID_REQUEST, message)
        elif household_id is not None:
            found = select(households.c.id).where(households.c.id == household_id)
            if db.execute(found).first() is None:
                raise TinkeeperError(ErrorCode.NOT_FOUND, "This household does not exist")
        db.execute(
            insert(invites).values(
                id=uuid4(),
                token_hash=hash_secret(token),
                kind=kind,
                household_id=household_id,
                user_id=user_id,
                created_by=creator.user.id if creator else None,
                created_at=created_at,
                expires_at=created_at + LIFETIMES[kind],
            )
        )
    # Behind the #, so that it is not sent to the server and does not end up in any log.
    return f"{settings.public_url}/invite#{token}"


def _check_creator(db: Connection, creator: Creator, household_id: UUID | None) -> None:
    """Their links are deleted when they are removed, so none may be added after that."""
    if not creator.as_server_admin:
        assert household_id is not None
        check_admin(db, household_id, creator.user.id)
        return
    here = select(users.c.id).where(users.c.id == creator.user.id, users.c.removed_at.is_(None))
    if db.execute(here.with_for_update().execution_options(**ALL_HOUSEHOLDS)).first() is None:
        raise TinkeeperError(ErrorCode.NOT_SIGNED_IN, "Sign in to continue")


def open_invites(db: Connection, household_id: UUID) -> list[OpenInvite]:
    """Of a household, those that expire first at the top."""
    rows = db.execute(
        select(invites, users.c.name.label("user_name"))
        .join_from(
            invites,
            users,
            (users.c.household_id == invites.c.household_id) & (users.c.id == invites.c.user_id),
            isouter=True,
        )
        .where(in_household(invites, household_id), invites.c.expires_at > now())
        .order_by(invites.c.expires_at, invites.c.id)
    )
    return [
        OpenInvite(row.id, InviteKind(row.kind), row.user_name, row.created_at, row.expires_at)
        for row in rows
    ]


def open_household_invites(db: Connection) -> list[OpenInvite]:
    """To new households, for server administrators."""
    rows = db.execute(
        select(invites)
        .where(invites.c.kind == InviteKind.HOUSEHOLD, invites.c.expires_at > now())
        .order_by(invites.c.expires_at, invites.c.id)
        .execution_options(**ALL_HOUSEHOLDS)
    )
    return [
        OpenInvite(row.id, InviteKind(row.kind), None, row.created_at, row.expires_at)
        for row in rows
    ]


def withdraw(db: Connection, household_id: UUID, invite_id: UUID) -> None:
    with transaction(db):
        if db.execute(delete(invites).where(one(invites, household_id, invite_id))).rowcount != 1:
            raise _not_found()


def withdraw_household_invite(db: Connection, invite_id: UUID) -> None:
    with transaction(db):
        deleted = db.execute(
            delete(invites)
            .where(invites.c.id == invite_id, invites.c.household_id.is_(None))
            .execution_options(**ALL_HOUSEHOLDS)
        )
        if deleted.rowcount != 1:
            raise _not_found()


def _not_found() -> TinkeeperError:
    return TinkeeperError(ErrorCode.NOT_FOUND, "This link was used or withdrawn already")


# Using a link


def find(db: Connection, token: str) -> OpenedInvite:
    """This does not use it up."""
    row = db.execute(
        select(
            invites,
            households.c.name.label("household"),
            users.c.name.label("user_name"),
            users.c.is_admin,
        )
        .join_from(invites, households, isouter=True)
        .join(users, users.c.id == invites.c.user_id, isouter=True)
        .where(invites.c.token_hash == hash_secret(token), invites.c.expires_at > now())
        .execution_options(**ALL_HOUSEHOLDS)
    ).one_or_none()
    if row is None:
        message = "This link was used already, has expired or was withdrawn. Ask for a new one."
        raise TinkeeperError(ErrorCode.NOT_FOUND, message)
    user = None
    if row.user_id is not None:
        user = User(id=row.user_id, name=row.user_name, is_admin=row.is_admin)
    kind = InviteKind(row.kind)
    return OpenedInvite(row.id, kind, row.household_id, row.household, user, row.created_by)


def accept(
    db: Connection, token: str, passkey: NewPasskey, name: str, household: str
) -> OpenedInvite:
    """Use the link up. The passkey belongs to a new user, or to the one who gets back in."""
    with transaction(db):
        invite = find(db, token)
        used = delete(invites).where(invites.c.id == invite.id)
        # Whoever deletes it has used it.
        if db.execute(used.execution_options(**ALL_HOUSEHOLDS)).rowcount != 1:
            raise _not_found()
        if invite.user is not None:
            if passkey.user_id != invite.user.id:
                raise TinkeeperError(ErrorCode.LOGIN_FAILED, "This passkey is for someone else")
            # So that they notice if it was somebody else who used the link
            passkey = replace(passkey, name=f"{passkey.name}, {_maker(db, invite)}")
        else:
            household_id = invite.household_id or create_household(db, household)
            db.execute(
                insert(users).values(
                    id=passkey.user_id,
                    household_id=household_id,
                    name=name,
                    is_admin=invite.starts_household,
                    is_server_admin=invite.kind == InviteKind.SETUP,
                    created_at=now(),
                    changed=touch(db, household_id),
                )
            )
        passkeys.add(db, passkey)
    return invite


def _maker(db: Connection, invite: OpenedInvite) -> str:
    """Whoever is not in the same household is an administrator of the server."""
    name = None
    if invite.household_id is not None and invite.created_by is not None:
        this = one(users, invite.household_id, invite.created_by)
        name = db.scalar(select(users.c.name).where(this))
    return f"with a link from {name or 'the administrator of the server'}"


def _delete_expired(db: Connection) -> None:
    db.execute(
        delete(invites).where(invites.c.expires_at <= now()).execution_options(**ALL_HOUSEHOLDS)
    )

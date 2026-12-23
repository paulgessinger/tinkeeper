"""Passkeys: creating them, signing in with them, and the list of a user's own."""

import hmac
import json
import logging
import secrets
import time
from collections.abc import Sequence
from dataclasses import dataclass
from datetime import datetime
from threading import Lock
from typing import Annotated, Any, cast
from uuid import UUID, uuid4

from fastapi import Depends, Request
from sqlalchemy import Connection, delete, func, insert, or_, select, update
from sqlalchemy.exc import IntegrityError
from webauthn import (
    generate_authentication_options,
    generate_registration_options,
    options_to_json,
    verify_authentication_response,
    verify_registration_response,
)
from webauthn.helpers import base64url_to_bytes, parse_client_data_json
from webauthn.helpers.structs import (
    AuthenticatorSelectionCriteria,
    PublicKeyCredentialDescriptor,
    ResidentKeyRequirement,
    UserVerificationRequirement,
)

from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import transaction
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.schema import ALL_HOUSEHOLDS, passkeys, users

CHALLENGE_LIFETIME = 600
NOBODY = UUID(int=0)
"""In the challenge for signing in, where the user is not known yet."""

log = logging.getLogger("uvicorn.error")


class Challenges:
    """Challenges that were given out, without remembering them.

    Each one is signed and holds when it expires and which user the new passkey is for, so
    asking for many of them takes no memory. Only those that were used are remembered, until
    they expire. A restart makes all of them invalid.
    """

    def __init__(self) -> None:
        self._key = secrets.token_bytes(32)
        self._used: dict[bytes, float] = {}
        self._lock = Lock()

    def new(self, user_id: UUID = NOBODY) -> bytes:
        expires = int(time.time() + CHALLENGE_LIFETIME).to_bytes(8)
        body = secrets.token_bytes(16) + expires + user_id.bytes
        return body + self._sign(body)

    def user_of(self, challenge: bytes) -> UUID | None:
        """Who it was made for. None if it is not ours or too old."""
        body, signature = challenge[:40], challenge[40:]
        if not hmac.compare_digest(self._sign(body), signature):
            return None
        return UUID(bytes=body[24:]) if _expiry(body) > time.time() else None

    def use(self, challenge: bytes) -> bool:
        """False if it was used before. Only for challenges with a valid answer."""
        with self._lock:
            current = time.time()
            self._used = {used: end for used, end in self._used.items() if end > current}
            if challenge in self._used:
                return False
            self._used[challenge] = _expiry(challenge)
            return True

    def _sign(self, body: bytes) -> bytes:
        return hmac.digest(self._key, body, "sha256")


def _expiry(challenge: bytes) -> float:
    return int.from_bytes(challenge[16:24])


def get_challenges(request: Request) -> Challenges:
    return cast(Challenges, request.app.state.challenges)


type PasskeyChallenges = Annotated[Challenges, Depends(get_challenges)]


@dataclass(frozen=True)
class NewPasskey:
    """Made by an authenticator and checked, but not stored yet."""

    user_id: UUID
    credential_id: bytes
    public_key: bytes
    sign_count: int
    name: str


@dataclass(frozen=True)
class Passkey:
    id: UUID
    name: str
    created_at: datetime
    last_used_at: datetime | None


# What the browser is asked for


def sign_in_options(settings: Settings, challenges: Challenges, known: Sequence[bytes] = ()) -> str:
    """Without a list of passkeys, the browser offers all it has for this server."""
    options = generate_authentication_options(
        rp_id=_host(settings),
        challenge=challenges.new(),
        timeout=CHALLENGE_LIFETIME * 1000,
        user_verification=UserVerificationRequirement.REQUIRED,
        allow_credentials=[PublicKeyCredentialDescriptor(id=one) for one in known],
    )
    return options_to_json(options)


def creation_options(
    settings: Settings,
    challenges: Challenges,
    user_id: UUID,
    user_name: str,
    existing: Sequence[bytes] = (),
) -> str:
    """The user does not have to exist yet. An authenticator refuses to add a second one."""
    options = generate_registration_options(
        rp_id=_host(settings),
        rp_name="Tinkeeper",
        user_id=user_id.bytes,
        # The page replaces it with the name that is typed there.
        user_name=user_name or "Tinkeeper",
        challenge=challenges.new(user_id),
        timeout=CHALLENGE_LIFETIME * 1000,
        authenticator_selection=AuthenticatorSelectionCriteria(
            resident_key=ResidentKeyRequirement.REQUIRED,
            require_resident_key=True,
            user_verification=UserVerificationRequirement.REQUIRED,
        ),
        exclude_credentials=[PublicKeyCredentialDescriptor(id=known) for known in existing],
    )
    return options_to_json(options)


# What it answers


def check_new(settings: Settings, challenges: Challenges, answer: str, name: str) -> NewPasskey:
    credential, challenge = _parse(answer)
    user_id = challenges.user_of(challenge)
    if user_id is None or user_id == NOBODY:
        raise _too_late()
    try:
        verified = verify_registration_response(
            credential=credential,
            expected_challenge=challenge,
            expected_rp_id=_host(settings),
            expected_origin=settings.public_url or "",
            require_user_verification=True,
        )
    except Exception as error:  # The library lets those of its parsers through.
        raise _failed("creating the passkey", error) from error
    if not challenges.use(challenge):
        raise _too_late()
    return NewPasskey(
        user_id=user_id,
        credential_id=verified.credential_id,
        public_key=verified.credential_public_key,
        sign_count=verified.sign_count,
        name=name.strip()[:200] or "Passkey",
    )


def sign_in(db: Connection, settings: Settings, challenges: Challenges, answer: str) -> UUID:
    """Return the user."""
    credential, challenge = _parse(answer)
    if challenges.user_of(challenge) != NOBODY:
        raise _too_late()
    with transaction(db):
        stored = db.execute(
            select(passkeys)
            .join_from(passkeys, users)
            .where(
                passkeys.c.credential_id == _credential_id(credential),
                users.c.removed_at.is_(None),
            )
            .execution_options(**ALL_HOUSEHOLDS)
        ).one_or_none()
        if stored is None:
            message = "This passkey is not known here. It may have been removed."
            raise TinkeeperError(ErrorCode.LOGIN_FAILED, message)
        try:
            verified = verify_authentication_response(
                credential=credential,
                expected_challenge=challenge,
                expected_rp_id=_host(settings),
                expected_origin=settings.public_url or "",
                credential_public_key=stored.public_key,
                credential_current_sign_count=stored.sign_count,
                require_user_verification=True,
            )
        except Exception as error:
            raise _failed("signing in", error) from error
        if not challenges.use(challenge):
            raise _too_late()
        # The count only goes up, or stays 0 for passkeys that are synchronised.
        updated = db.execute(
            update(passkeys)
            .where(
                passkeys.c.id == stored.id,
                or_(
                    passkeys.c.sign_count < verified.new_sign_count,
                    passkeys.c.sign_count == 0,
                ),
            )
            .values(sign_count=verified.new_sign_count, last_used_at=now())
        )
        if updated.rowcount != 1:
            raise _failed("signing in", "the passkey was used by someone else meanwhile")
    return stored.user_id


def _parse(answer: str) -> tuple[dict[str, Any], bytes]:
    """The answer of the browser, and the challenge it was made with."""
    try:
        credential = json.loads(answer)
        client_data = base64url_to_bytes(credential["response"]["clientDataJSON"])
        return credential, parse_client_data_json(client_data).challenge
    except Exception as error:
        raise _failed("reading the passkey", error) from error


def _credential_id(credential: dict[str, Any]) -> bytes:
    try:
        return base64url_to_bytes(credential["rawId"])
    except Exception as error:
        raise _failed("reading the passkey", error) from error


def _host(settings: Settings) -> str:
    if settings.host is None:
        message = "Passkeys need the public address of this server (TINKEEPER_PUBLIC_URL)"
        raise TinkeeperError(ErrorCode.LOGIN_FAILED, message)
    return settings.host


def _too_late() -> TinkeeperError:
    return TinkeeperError(ErrorCode.LOGIN_FAILED, "This took too long, please try again")


def _failed(what: str, reason: object) -> TinkeeperError:
    # Quoted, because parts of it can come from the browser.
    log.warning("Passkeys: %s failed: %r", what, str(reason)[:300])
    return TinkeeperError(ErrorCode.LOGIN_FAILED, "The passkey did not work, please try again")


# What is stored


def add(db: Connection, new: NewPasskey) -> None:
    """Within the caller's transaction, which has checked that the user may have it."""
    try:
        with db.begin_nested():
            db.execute(
                insert(passkeys).values(
                    id=uuid4(),
                    credential_id=new.credential_id,
                    user_id=new.user_id,
                    public_key=new.public_key,
                    sign_count=new.sign_count,
                    name=new.name,
                    created_at=now(),
                )
            )
    except IntegrityError:
        raise _failed("creating the passkey", "it exists already") from None


def list_passkeys(db: Connection, user_id: UUID) -> list[Passkey]:
    """Oldest first."""
    rows = db.execute(
        select(passkeys)
        .where(passkeys.c.user_id == user_id)
        .order_by(passkeys.c.created_at, passkeys.c.id)
    )
    return [Passkey(row.id, row.name, row.created_at, row.last_used_at) for row in rows]


def credential_ids(db: Connection, user_id: UUID) -> list[bytes]:
    return list(db.scalars(select(passkeys.c.credential_id).where(passkeys.c.user_id == user_id)))


def remove(db: Connection, user_id: UUID, passkey_id: UUID) -> None:
    """Not the last one, because it may be the only way to sign in."""
    own = (passkeys.c.user_id == user_id) & (passkeys.c.id == passkey_id)
    others = passkeys.alias()
    other = select(others.c.id).where(others.c.user_id == user_id, others.c.id != passkey_id)
    with transaction(db):
        if db.execute(delete(passkeys).where(own, other.exists())).rowcount == 1:
            return
        if db.scalar(select(func.count()).select_from(passkeys).where(own)):
            message = "This is your only passkey. Add another one before you remove it."
            raise TinkeeperError(ErrorCode.INVALID_REQUEST, message)
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This passkey does not exist")

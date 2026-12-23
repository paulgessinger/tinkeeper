"""The account page: the own name, passkeys and sessions."""

from typing import Annotated
from uuid import UUID

from fastapi import APIRouter, Form, Request, Response
from sqlalchemy import Connection

from tinkeeper import auth, passkeys
from tinkeeper.auth import RecentSession, SignedIn, WebSession
from tinkeeper.config import Settings
from tinkeeper.db import transaction
from tinkeeper.deps import AppSettings, Db
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.passkeys import Challenges, PasskeyChallenges
from tinkeeper.routes.pages import DONE, FROM_THIS_SITE, clean_name, go, page
from tinkeeper.routes.signin import can_use_passkeys, device

router = APIRouter(include_in_schema=False)


@router.get("/account")
def account_page(
    request: Request,
    db: Db,
    settings: AppSettings,
    challenges: PasskeyChallenges,
    session: WebSession,
    done: str = "",
) -> Response:
    return _account_page(request, db, settings, challenges, session, done=DONE.get(done))


@router.post("/account/name", dependencies=FROM_THIS_SITE)
def change_name(
    request: Request,
    db: Db,
    settings: AppSettings,
    challenges: PasskeyChallenges,
    session: WebSession,
    name: Annotated[str, Form()] = "",
) -> Response:
    try:
        auth.rename_user(db, session.household_id, session.user.id, clean_name(name))
    except TinkeeperError as error:
        return _account_page(request, db, settings, challenges, session, error)
    return go("/account", "name-changed")


@router.post("/account/passkeys", dependencies=FROM_THIS_SITE)
def add_passkey(
    request: Request,
    db: Db,
    settings: AppSettings,
    challenges: PasskeyChallenges,
    session: WebSession,
    name: Annotated[str, Form()] = "",
    passkey: Annotated[str, Form()] = "",
) -> Response:
    try:
        label = clean_name(name) if name else device(request)
        new = passkeys.check_new(settings, challenges, passkey, label)
        if new.user_id != session.user.id:
            raise TinkeeperError(ErrorCode.LOGIN_FAILED, "This passkey is for someone else")
        with transaction(db):
            passkeys.add(db, new)
    except TinkeeperError as error:
        return _account_page(request, db, settings, challenges, session, error)
    return go("/account", "passkey-added")


@router.post("/account/passkeys/{passkey_id}/delete", dependencies=FROM_THIS_SITE)
def remove_passkey(
    request: Request,
    db: Db,
    settings: AppSettings,
    challenges: PasskeyChallenges,
    session: RecentSession,
    passkey_id: UUID,
) -> Response:
    try:
        passkeys.remove(db, session.user.id, passkey_id)
    except TinkeeperError as error:
        if error.code == ErrorCode.NOT_FOUND:
            raise
        return _account_page(request, db, settings, challenges, session, error)
    return go("/account", "passkey-removed")


@router.post("/account/sessions/{session_id}/end", dependencies=FROM_THIS_SITE)
def end_session(db: Db, session: WebSession, session_id: UUID) -> Response:
    auth.end_session(db, session.user.id, session_id)
    return go("/account", "session-ended")


def _account_page(
    request: Request,
    db: Connection,
    settings: Settings,
    challenges: Challenges,
    session: SignedIn,
    error: TinkeeperError | None = None,
    done: str | None = None,
) -> Response:
    user = session.user
    options = None
    here = can_use_passkeys(request, settings)
    # A passkey for this user can only be made with these, so a stolen session does not
    # become access for good.
    if here and session.is_recent:
        existing = passkeys.credential_ids(db, user.id)
        options = passkeys.creation_options(settings, challenges, user.id, user.name, existing)
    context: dict[str, object] = {
        "passkeys": passkeys.list_passkeys(db, user.id),
        "options": options,
        "can_confirm": here,
        "device": device(request),
        "sessions": auth.list_sessions(db, user.id),
        "this_session": session.session_id,
        "message": error.message if error else None,
        "done": done,
    }
    status_code = error.status if error else 200
    return page(request, "account.html", context, status_code, session, has_script=True)

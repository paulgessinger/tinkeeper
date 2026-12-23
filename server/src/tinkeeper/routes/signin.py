"""Signing in and out, and opening an invite."""

import re
from dataclasses import dataclass
from typing import Annotated
from urllib.parse import urlencode, urlsplit
from uuid import UUID, uuid4

from fastapi import APIRouter, Depends, Form, HTTPException, Request, Response, status
from fastapi.responses import RedirectResponse
from sqlalchemy import Connection

from tinkeeper import auth, invites, passkeys
from tinkeeper.auth import SESSION_COOKIE, SignedIn, WebSession
from tinkeeper.config import Settings
from tinkeeper.deps import AppSettings, Db
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.households import household_names
from tinkeeper.invites import InviteKind, OpenedInvite
from tinkeeper.passkeys import Challenges, PasskeyChallenges
from tinkeeper.public import LIMITED
from tinkeeper.routes.pages import FROM_THIS_SITE, clean_name, go, page

APP_CALLBACK = "tinkeeper://login"

router = APIRouter(include_in_schema=False)


@dataclass(frozen=True)
class AppLogin:
    """What the app passed to ``/login``. The web interface passes nothing."""

    state: str
    code_challenge: str

    @property
    def query(self) -> dict[str, str]:
        return {"client": "app", "state": self.state, "code_challenge": self.code_challenge}


@dataclass(frozen=True)
class InvalidLogin:
    pass


def _login_target(request: Request) -> AppLogin | InvalidLogin | None:
    query = request.query_params
    if "client" not in query:
        return None
    state, challenge = query.get("state", ""), query.get("code_challenge", "")
    # Without padding, a SHA-256 hash in base64 has 43 characters.
    if (
        query["client"] == "app"
        and re.fullmatch(r"[\x21-\x7e]{1,512}", state)
        and re.fullmatch(r"[A-Za-z0-9_-]{43}", challenge)
    ):
        return AppLogin(state, challenge)
    return InvalidLogin()


type LoginTarget = Annotated[AppLogin | InvalidLogin | None, Depends(_login_target)]


def finish_login(
    request: Request,
    db: Connection,
    settings: Settings,
    target: AppLogin | None,
    user_id: UUID,
    *,
    then: str = "/",
) -> Response:
    """The end of every login method, once it is known who is signing in."""
    if target is not None:
        code = auth.start_app_login(db, user_id, target.code_challenge)
        query = urlencode({"code": code, "state": target.state})
        response = RedirectResponse(f"{APP_CALLBACK}?{query}", status.HTTP_303_SEE_OTHER)
    else:
        token = auth.start_web_session(db, user_id, settings.web_session_lifetime)
        response = go(then)
        response.set_cookie(
            SESSION_COOKIE,
            token,
            max_age=int(settings.web_session_lifetime.total_seconds()),
            httponly=True,
            samesite="lax",
            secure=_is_secure(request, settings),
        )
    response.headers["Cache-Control"] = "no-store"
    return response


def _is_secure(request: Request, settings: Settings) -> bool:
    if settings.public_url is not None and not settings.dev_login:
        return settings.public_url.startswith("https:")
    return request.url.scheme != "http"


@router.get("/login")
def login_page(
    request: Request,
    db: Db,
    settings: AppSettings,
    challenges: PasskeyChallenges,
    target: LoginTarget,
) -> Response:
    if problem := _login_problem(request, settings, target):
        return problem
    return _login_page(request, db, settings, challenges, _app(target))


@router.post("/login/passkey", dependencies=[LIMITED, *FROM_THIS_SITE])
def passkey_login(
    request: Request,
    db: Db,
    settings: AppSettings,
    challenges: PasskeyChallenges,
    target: LoginTarget,
    passkey: Annotated[str, Form()] = "",
) -> Response:
    if problem := _login_problem(request, settings, target):
        return problem
    try:
        user_id = passkeys.sign_in(db, settings, challenges, passkey)
    except TinkeeperError as error:
        return _login_page(request, db, settings, challenges, _app(target), error.message)
    return finish_login(request, db, settings, _app(target), user_id)


def _app(target: AppLogin | InvalidLogin | None) -> AppLogin | None:
    """After ``_login_problem``, which has refused an invalid one."""
    assert not isinstance(target, InvalidLogin)
    return target


@router.post("/login", dependencies=FROM_THIS_SITE)
def dev_login(
    request: Request,
    db: Db,
    settings: AppSettings,
    challenges: PasskeyChallenges,
    target: LoginTarget,
    name: Annotated[str, Form()] = "",
    household: Annotated[str, Form()] = "",
    is_admin: Annotated[bool, Form()] = False,
    is_server_admin: Annotated[bool, Form()] = False,
) -> Response:
    if problem := _login_problem(request, settings, target):
        return problem
    if not settings.dev_login:
        raise HTTPException(status.HTTP_405_METHOD_NOT_ALLOWED, "This login is switched off")
    app = _app(target)
    try:
        name, household = clean_name(name), clean_name(household)
    except TinkeeperError:
        message = "Enter names of up to 200 characters."
        return _login_page(request, db, settings, challenges, app, message, 422)
    user_id = auth.dev_user(db, name, household, is_admin=is_admin, is_server_admin=is_server_admin)
    return finish_login(request, db, settings, app, user_id)


@router.post("/logout", dependencies=FROM_THIS_SITE)
def logout(request: Request, db: Db) -> Response:
    if token := request.cookies.get(SESSION_COOKIE):
        auth.sign_out(db, token)
    response = go("/login")
    response.delete_cookie(SESSION_COOKIE, httponly=True, samesite="lax")
    return response


def _login_problem(
    request: Request, settings: Settings, target: AppLogin | InvalidLogin | None
) -> Response | None:
    if not settings.dev_login and settings.public_url is None:
        message = "Login is not configured on this server."
        return page(request, "message.html", {"message": message}, 503)
    if isinstance(target, InvalidLogin):
        message = "This login link is not valid. Start again from the app."
        return page(request, "message.html", {"message": message}, 400)
    return None


def can_use_passkeys(request: Request, settings: Settings) -> bool:
    """During development the server is also used at addresses that passkeys do not work at."""
    if settings.public_url is None:
        return False
    return not settings.dev_login or request.url.netloc == urlsplit(settings.public_url).netloc


def _login_page(
    request: Request,
    db: Connection,
    settings: Settings,
    challenges: Challenges,
    app: AppLogin | None,
    message: str | None = None,
    status_code: int | None = None,
) -> Response:
    """With a message if signing in did not work. Trying again still leads back to the app."""
    has_passkeys = can_use_passkeys(request, settings)
    context: dict[str, object] = {
        "message": message,
        "options": passkeys.sign_in_options(settings, challenges) if has_passkeys else None,
        "query": f"?{urlencode(app.query)}" if app else "",
        "households": (household_names(db) or ["Home"]) if settings.dev_login else None,
    }
    status_code = status_code or (400 if message else 200)
    return page(request, "login.html", context, status_code, has_script=True)


# Using the passkey again

AFTER_CONFIRMING = {"server": "/server", "settings": "/settings", "account": "/account"}


@router.get("/confirm")
def confirm_page(
    request: Request,
    db: Db,
    settings: AppSettings,
    challenges: PasskeyChallenges,
    session: WebSession,
    then: str = "",
) -> Response:
    return _confirm_page(request, db, settings, challenges, session, then)


@router.post("/confirm", dependencies=FROM_THIS_SITE)
def confirm(
    request: Request,
    db: Db,
    settings: AppSettings,
    challenges: PasskeyChallenges,
    session: WebSession,
    then: str = "",
    passkey: Annotated[str, Form()] = "",
) -> Response:
    """Start a new session in place of this one, so that a copy of the old cookie is worthless."""
    try:
        if passkeys.sign_in(db, settings, challenges, passkey) != session.user.id:
            raise TinkeeperError(ErrorCode.LOGIN_FAILED, "This passkey is for someone else")
    except TinkeeperError as error:
        return _confirm_page(request, db, settings, challenges, session, then, error)
    auth.end_session(db, session.user.id, session.session_id)
    path = AFTER_CONFIRMING.get(then, "/")
    return finish_login(request, db, settings, None, session.user.id, then=path)


def _confirm_page(
    request: Request,
    db: Connection,
    settings: Settings,
    challenges: Challenges,
    session: SignedIn,
    then: str,
    error: TinkeeperError | None = None,
) -> Response:
    known = passkeys.credential_ids(db, session.user.id)
    options = None
    if known and can_use_passkeys(request, settings):
        options = passkeys.sign_in_options(settings, challenges, known)
    context: dict[str, object] = {
        "options": options,
        "then": then if then in AFTER_CONFIRMING else "",
        "message": error.message if error else None,
    }
    status_code = error.status if error else 200
    return page(request, "confirm.html", context, status_code, session, has_script=True)


# Invites


@router.get("/invite")
def open_invite(request: Request) -> Response:
    """The browser does not tell the server what is behind the #, so a script sends it."""
    return page(request, "invite_open.html", {}, has_script=True)


@router.post("/invite", dependencies=[LIMITED, *FROM_THIS_SITE])
def show_invite(
    request: Request,
    db: Db,
    settings: AppSettings,
    challenges: PasskeyChallenges,
    token: Annotated[str, Form()] = "",
) -> Response:
    invite = invites.find(db, token)
    return _invite_page(request, db, settings, challenges, invite, token)


@router.post("/invite/accept", dependencies=[LIMITED, *FROM_THIS_SITE])
def accept_invite(
    request: Request,
    db: Db,
    settings: AppSettings,
    challenges: PasskeyChallenges,
    token: Annotated[str, Form()] = "",
    name: Annotated[str, Form()] = "",
    household: Annotated[str, Form()] = "",
    passkey: Annotated[str, Form()] = "",
) -> Response:
    invite = invites.find(db, token)
    try:
        user_name = "" if invite.kind == InviteKind.RECOVERY else clean_name(name)
        household_name = clean_name(household) if invite.starts_household else ""
        new = passkeys.check_new(settings, challenges, passkey, device(request))
        invites.accept(db, token, new, user_name, household_name)
    except TinkeeperError as error:
        if error.code == ErrorCode.NOT_FOUND:
            raise
        typed = (name, household)
        return _invite_page(request, db, settings, challenges, invite, token, error, typed)
    then = "/account" if invite.kind == InviteKind.RECOVERY else "/welcome"
    return finish_login(request, db, settings, None, new.user_id, then=then)


def _invite_page(
    request: Request,
    db: Connection,
    settings: Settings,
    challenges: Challenges,
    invite: OpenedInvite,
    token: str,
    error: TinkeeperError | None = None,
    typed: tuple[str, str] = ("", ""),
) -> Response:
    if invite.user is not None:
        existing = passkeys.credential_ids(db, invite.user.id)
        user_id, user_name = invite.user.id, invite.user.name
    else:
        existing, user_id, user_name = [], uuid4(), ""
    context: dict[str, object] = {
        "invite": invite,
        "token": token,
        "options": passkeys.creation_options(settings, challenges, user_id, user_name, existing),
        "message": error.message if error else None,
        "typed_name": typed[0],
        "typed_household": typed[1],
    }
    status_code = error.status if error else 200
    return page(request, "invite.html", context, status_code, has_script=True)


@router.get("/welcome")
def welcome_page(request: Request, settings: AppSettings, session: WebSession) -> Response:
    """How to get the app. Shown after joining, and linked from the account page."""
    address = settings.public_url or str(request.base_url).rstrip("/")
    context: dict[str, object] = {
        "address": address,
        "connect": f"tinkeeper://connect?{urlencode({'server': address})}",
        "apps": [
            (name, url)
            for name, url in (
                ("iPhone", settings.ios_app_url),
                ("Android", settings.android_app_url),
            )
            if url
        ],
    }
    return page(request, "welcome.html", context, session=session)


def device(request: Request) -> str:
    """A name for a new passkey, which only helps to tell them apart."""
    agent = request.headers.get("user-agent", "")
    names = {"iPhone": "iPhone", "iPad": "iPad", "Android": "Android", "Macintosh": "Mac"}
    names |= {"Windows": "Windows", "Linux": "Linux"}
    return next((name for sign, name in names.items() if sign in agent), "Passkey")

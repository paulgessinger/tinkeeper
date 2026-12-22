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
from tinkeeper.auth import SESSION_COOKIE, Identity, WebSession
from tinkeeper.config import Settings
from tinkeeper.deps import AppSettings, Db
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.households import household_names
from tinkeeper.invites import InviteKind, OpenedInvite
from tinkeeper.oidc import LoginAttempt, Oidc
from tinkeeper.passkeys import Challenges, PasskeyChallenges
from tinkeeper.public import LIMITED
from tinkeeper.routes.pages import FROM_THIS_SITE, clean_name, go, page

APP_CALLBACK = "tinkeeper://login"

LOGIN_COOKIE = "tinkeeper_login"
LOGIN_LIFETIME = 600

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
    is_server_admin: bool = False,
    then: str = "/",
) -> Response:
    """The end of every login method, once it is known who is signing in.

    The app never gets the rights of a server administrator.
    """
    if target is not None:
        code = auth.start_app_login(db, user_id, target.code_challenge)
        query = urlencode({"code": code, "state": target.state})
        response = RedirectResponse(f"{APP_CALLBACK}?{query}", status.HTTP_303_SEE_OTHER)
    else:
        token = auth.start_web_session(
            db, user_id, settings.web_session_lifetime, is_server_admin=is_server_admin
        )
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


@router.get("/login/start", dependencies=[LIMITED])
def start_login(
    request: Request,
    db: Db,
    settings: AppSettings,
    challenges: PasskeyChallenges,
    oidc: Oidc,
    target: LoginTarget,
) -> Response:
    if problem := _login_problem(request, settings, target):
        return problem
    if oidc is None:
        return go("/login")
    app = _app(target)
    attempt = LoginAttempt.new(app.state, app.code_challenge) if app else LoginAttempt.new()
    try:
        return _to_provider(settings, oidc, attempt)
    except TinkeeperError:
        message = f"{settings.oidc_name} cannot be reached at the moment."
        return _login_page(request, db, settings, challenges, app, message, 503)


@router.post("/account/connect", dependencies=FROM_THIS_SITE)
def connect_provider(settings: AppSettings, oidc: Oidc, session: WebSession) -> Response:
    """Let this user also sign in with OIDC."""
    if oidc is None:
        raise HTTPException(status.HTTP_409_CONFLICT, "No provider is configured.")
    try:
        return _to_provider(settings, oidc, LoginAttempt.new(connects=str(session.user.id)))
    except TinkeeperError:
        message = f"{settings.oidc_name} cannot be reached at the moment."
        raise HTTPException(status.HTTP_503_SERVICE_UNAVAILABLE, message) from None


def _to_provider(settings: Settings, oidc: Oidc, attempt: LoginAttempt) -> Response:
    assert oidc is not None
    url = oidc.login_url(attempt, _callback(settings))
    response = RedirectResponse(url, status.HTTP_303_SEE_OTHER, {"Cache-Control": "no-store"})
    response.set_cookie(
        LOGIN_COOKIE,
        attempt.to_cookie(),
        max_age=LOGIN_LIFETIME,
        path="/login",
        httponly=True,
        # Not strict, or it would be missing when the provider sends the browser back.
        samesite="lax",
        secure=_callback(settings).startswith("https:"),
    )
    return response


@router.get("/login/callback", dependencies=[LIMITED])
def oidc_callback(
    request: Request, db: Db, settings: AppSettings, challenges: PasskeyChallenges, oidc: Oidc
) -> Response:
    if oidc is None:
        return go("/login")
    query = request.query_params
    attempt = LoginAttempt.from_cookie(request.cookies.get(LOGIN_COOKIE, ""))
    app = None
    message = None
    response = None
    if attempt is None:
        message = "This took too long. Please sign in again."
    else:
        app = _app_login(attempt)
        if query.get("error") == "access_denied":
            message = "You were not signed in."
        else:
            try:
                identity = oidc.finish(
                    attempt,
                    query.get("state", ""),
                    query.get("code", ""),
                    query.get("iss"),
                    _callback(settings),
                )
                if attempt.connects is not None:
                    response = _connect(request, db, attempt.connects, identity)
                else:
                    user_id = auth.oidc_user(db, identity)
                    response = finish_login(
                        request, db, settings, app, user_id, is_server_admin=True
                    )
            except TinkeeperError as error:
                message = error.message
    if response is None:
        response = _login_page(request, db, settings, challenges, app, message)
    response.delete_cookie(LOGIN_COOKIE, path="/login", httponly=True, samesite="lax")
    return response


def _connect(request: Request, db: Connection, user_id: str, identity: Identity) -> Response:
    """Only for the one who asked for it, who still has to be signed in here."""
    session = auth.web_session(request, db)
    if str(session.user.id) != user_id:
        message = "Someone else has signed in meanwhile. Please try again."
        raise TinkeeperError(ErrorCode.LOGIN_FAILED, message)
    auth.connect_identity(db, session.user.id, identity)
    return go("/account", "connected")


def _app(target: AppLogin | InvalidLogin | None) -> AppLogin | None:
    """After ``_login_problem``, which has refused an invalid one."""
    assert not isinstance(target, InvalidLogin)
    return target


def _app_login(attempt: LoginAttempt) -> AppLogin | None:
    if attempt.app_state is None or attempt.app_challenge is None:
        return None
    return AppLogin(attempt.app_state, attempt.app_challenge)


def _callback(settings: Settings) -> str:
    """Has to be allowed at the provider."""
    return f"{settings.public_url}/login/callback"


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
    user_id = auth.dev_user(db, name, household, is_admin=is_admin)
    return finish_login(request, db, settings, app, user_id, is_server_admin=is_server_admin)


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
        "provider": settings.oidc_name if settings.oidc_issuer else None,
        "query": f"?{urlencode(app.query)}" if app else "",
        "households": (household_names(db) or ["Home"]) if settings.dev_login else None,
    }
    status_code = status_code or (400 if message else 200)
    return page(request, "login.html", context, status_code, has_script=True)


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
        household_name = clean_name(household) if invite.kind == InviteKind.HOUSEHOLD else ""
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

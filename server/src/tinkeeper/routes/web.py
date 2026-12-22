"""Web pages: signing in and out. The pages for the stock are still to be written."""

import re
from dataclasses import dataclass
from pathlib import Path
from typing import Annotated
from urllib.parse import urlencode, urlsplit

from fastapi import APIRouter, Depends, Form, HTTPException, Request, Response, status
from fastapi.responses import RedirectResponse
from fastapi.templating import Jinja2Templates
from sqlalchemy import Connection

from tinkeeper import auth
from tinkeeper.auth import SESSION_COOKIE, Identity
from tinkeeper.config import Settings
from tinkeeper.deps import AppSettings, Db
from tinkeeper.errors import TinkeeperError

APP_CALLBACK = "tinkeeper://login"
DEV_ISSUER = "dev"

templates = Jinja2Templates(directory=Path(__file__).parents[1] / "templates")


def _same_origin(request: Request) -> None:
    """Refuse forms sent by other sites. Browsers always say where a POST comes from.

    ``Sec-Fetch-Site`` is only sent over HTTPS and to localhost, ``Origin`` always is.
    """
    site = request.headers.get("sec-fetch-site")
    if site is not None:
        allowed = site == "same-origin"
    else:
        origin = urlsplit(request.headers.get("origin", ""))
        # Without the scheme, which is a different one behind a proxy.
        allowed = origin.netloc != "" and origin.netloc == request.headers.get("host")
    if not allowed:
        raise HTTPException(status.HTTP_403_FORBIDDEN, "This form was sent by another site")


router = APIRouter(include_in_schema=False)
"""Every route that changes something needs ``FROM_THIS_SITE``."""

FROM_THIS_SITE = [Depends(_same_origin)]


@dataclass(frozen=True)
class AppLogin:
    """What the app passed to ``/login``. The web interface passes nothing."""

    state: str
    code_challenge: str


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
    identity: Identity,
) -> Response:
    """The end of every login method, once it is known who is signing in."""
    if target is not None:
        code = auth.start_app_login(db, identity, target.code_challenge)
        query = urlencode({"code": code, "state": target.state})
        response = RedirectResponse(f"{APP_CALLBACK}?{query}", status.HTTP_303_SEE_OTHER)
    else:
        token = auth.start_web_session(db, identity, settings.web_session_lifetime)
        response = RedirectResponse("/", status.HTTP_303_SEE_OTHER)
        response.set_cookie(
            SESSION_COOKIE,
            token,
            max_age=int(settings.web_session_lifetime.total_seconds()),
            httponly=True,
            samesite="lax",
            secure=request.url.scheme != "http",
        )
    response.headers["Cache-Control"] = "no-store"
    return response


@router.get("/login")
def login_page(request: Request, settings: AppSettings, target: LoginTarget) -> Response:
    return _login_problem(request, settings, target) or _dev_login_page(request)


@router.post("/login", dependencies=FROM_THIS_SITE)
def dev_login(
    request: Request,
    db: Db,
    settings: AppSettings,
    target: LoginTarget,
    name: Annotated[str, Form()] = "",
    is_admin: Annotated[bool, Form()] = False,
) -> Response:
    if problem := _login_problem(request, settings, target):
        return problem
    assert not isinstance(target, InvalidLogin)
    name = name.strip()
    if not 1 <= len(name) <= 200:
        return _dev_login_page(request, "Enter a name of up to 200 characters.")
    identity = Identity(DEV_ISSUER, name.casefold(), name, is_admin)
    return finish_login(request, db, settings, target, identity)


@router.post("/logout", dependencies=FROM_THIS_SITE)
def logout(request: Request, db: Db) -> Response:
    if token := request.cookies.get(SESSION_COOKIE):
        auth.sign_out(db, token)
    response = RedirectResponse("/login", status.HTTP_303_SEE_OTHER)
    response.delete_cookie(SESSION_COOKIE, httponly=True, samesite="lax")
    return response


@router.get("/")
def home(request: Request, db: Db) -> Response:
    try:
        session = auth.web_session(request, db)
    except TinkeeperError:
        return RedirectResponse("/login", status.HTTP_303_SEE_OTHER)
    return _page(request, "home.html", {"user": session.user})


def _login_problem(
    request: Request, settings: Settings, target: AppLogin | InvalidLogin | None
) -> Response | None:
    if not settings.dev_login:
        message = "Login is not configured on this server."
        return _page(request, "message.html", {"message": message}, 503)
    if isinstance(target, InvalidLogin):
        message = "This login link is not valid. Start again from the app."
        return _page(request, "message.html", {"message": message}, 400)
    return None


def _dev_login_page(request: Request, error: str | None = None) -> Response:
    return _page(request, "dev_login.html", {"error": error}, 422 if error else 200)


def _page(
    request: Request, template: str, context: dict[str, object], status_code: int = 200
) -> Response:
    headers = {
        "Cache-Control": "no-store",
        # No form-action: it would also block the redirect to the app.
        "Content-Security-Policy": "default-src 'none'; style-src 'self'; frame-ancestors 'none'",
    }
    return templates.TemplateResponse(request, template, context, status_code, headers)

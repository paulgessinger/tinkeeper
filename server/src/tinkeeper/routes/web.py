"""Web pages: signing in and out, the stock for everyone, and settings for administrators."""

import re
from dataclasses import dataclass
from pathlib import Path
from typing import Annotated, Any, cast
from urllib.parse import urlencode, urlsplit
from uuid import UUID, uuid4

from fastapi import APIRouter, Depends, Form, HTTPException, Request, Response, status
from fastapi.responses import FileResponse, RedirectResponse
from fastapi.templating import Jinja2Templates
from pydantic import ValidationError
from sqlalchemy import Connection

from tinkeeper import admin, auth, offcopy, presentation, stock
from tinkeeper.auth import SESSION_COOKIE, SignedIn, WebAdmin, WebSession
from tinkeeper.clock import local, today
from tinkeeper.config import Settings
from tinkeeper.deps import AppSettings, Db
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.households import household_names
from tinkeeper.models import LocationCreate, Package, PackageShape, Product
from tinkeeper.oidc import LoginAttempt, Oidc
from tinkeeper.schema import events

APP_CALLBACK = "tinkeeper://login"

LOGIN_COOKIE = "tinkeeper_login"
LOGIN_LIFETIME = 600

HISTORY_PAGE = 50
LATEST_CHANGES = 5

DONE = {
    "location-added": "The location was added.",
    "location-renamed": "The location was renamed.",
    "location-deleted": "The location was deleted.",
    "update-started": "The update was started. It can take a few minutes.",
    "sessions-ended": "All sessions of this user were ended.",
}
"""Messages after a redirect. The address only holds the key, so nobody can make up others."""

ICONS = Path(__file__).parents[1] / "static" / "root"
"""Copies of ``brand/web``."""
ICON_TYPES = {
    "apple-touch-icon.png": "image/png",
    "favicon-32.png": "image/png",
    "favicon.ico": "image/vnd.microsoft.icon",
    "favicon.svg": "image/svg+xml",
    "icon-192.png": "image/png",
    "icon-512.png": "image/png",
    "icon-maskable-512.png": "image/png",
    "manifest.webmanifest": "application/manifest+json",
}

templates = Jinja2Templates(directory=Path(__file__).parents[1] / "templates")
cast(dict[str, Any], templates.env.globals)["shapes"] = presentation.PACKAGES["shapes"]
cast(dict[str, Any], templates.env.filters).update(
    day=presentation.day,
    past_day=presentation.past_day,
    full_date=presentation.full_date,
    local=local,
    size=presentation.size,
    minimum=presentation.minimum,
    describe=presentation.describe,
    shelf=presentation.shelf,
)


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
    user_id: UUID,
) -> Response:
    """The end of every login method, once it is known who is signing in."""
    if target is not None:
        code = auth.start_app_login(db, user_id, target.code_challenge)
        query = urlencode({"code": code, "state": target.state})
        response = RedirectResponse(f"{APP_CALLBACK}?{query}", status.HTTP_303_SEE_OTHER)
    else:
        token = auth.start_web_session(db, user_id, settings.web_session_lifetime)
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
def login_page(request: Request, db: Db, settings: AppSettings, target: LoginTarget) -> Response:
    if problem := _login_problem(request, settings, target):
        return problem
    if settings.dev_login:
        return _dev_login_page(request, db)
    if target is not None:
        # The app has its own button, so nobody has to press another one.
        return RedirectResponse(f"/login/start?{request.url.query}", status.HTTP_303_SEE_OTHER)
    return _login_page(request, settings)


@router.get("/login/start")
def start_login(
    request: Request, settings: AppSettings, oidc: Oidc, target: LoginTarget
) -> Response:
    if problem := _login_problem(request, settings, target):
        return problem
    if oidc is None:
        return RedirectResponse("/login", status.HTTP_303_SEE_OTHER)
    if isinstance(target, AppLogin):
        attempt = LoginAttempt.new(target.state, target.code_challenge)
    else:
        attempt = LoginAttempt.new()
    try:
        url = oidc.login_url(attempt, _callback(request))
    except TinkeeperError:
        message = f"{settings.oidc_name} cannot be reached at the moment."
        return _login_page(request, settings, message, attempt, 503)
    response = RedirectResponse(url, status.HTTP_303_SEE_OTHER, {"Cache-Control": "no-store"})
    response.set_cookie(
        LOGIN_COOKIE,
        attempt.to_cookie(),
        max_age=LOGIN_LIFETIME,
        path="/login",
        httponly=True,
        # Not strict, or it would be missing when the provider sends the browser back.
        samesite="lax",
        secure=request.url.scheme != "http",
    )
    return response


@router.get("/login/callback")
def oidc_callback(request: Request, db: Db, settings: AppSettings, oidc: Oidc) -> Response:
    if oidc is None:
        return RedirectResponse("/login", status.HTTP_303_SEE_OTHER)
    query = request.query_params
    attempt = LoginAttempt.from_cookie(request.cookies.get(LOGIN_COOKIE, ""))
    if attempt is None:
        response = _login_page(request, settings, "This took too long. Please sign in again.")
    elif query.get("error") == "access_denied":
        response = _login_page(request, settings, "You were not signed in.", attempt)
    else:
        try:
            identity = oidc.finish(
                attempt,
                query.get("state", ""),
                query.get("code", ""),
                query.get("iss"),
                _callback(request),
            )
        except TinkeeperError as error:
            response = _login_page(request, settings, error.message, attempt)
        else:
            user_id = auth.oidc_user(db, identity)
            response = finish_login(request, db, settings, _app_login(attempt), user_id)
    response.delete_cookie(LOGIN_COOKIE, path="/login", httponly=True, samesite="lax")
    return response


def _app_login(attempt: LoginAttempt) -> AppLogin | None:
    if attempt.app_state is None or attempt.app_challenge is None:
        return None
    return AppLogin(attempt.app_state, attempt.app_challenge)


def _callback(request: Request) -> str:
    """Has to be allowed at the provider, which also protects against a forged host."""
    return str(request.url_for("oidc_callback"))


@router.post("/login", dependencies=FROM_THIS_SITE)
def dev_login(
    request: Request,
    db: Db,
    settings: AppSettings,
    target: LoginTarget,
    name: Annotated[str, Form()] = "",
    household: Annotated[str, Form()] = "",
    is_admin: Annotated[bool, Form()] = False,
) -> Response:
    if problem := _login_problem(request, settings, target):
        return problem
    if not settings.dev_login:
        raise HTTPException(status.HTTP_405_METHOD_NOT_ALLOWED, "This login is switched off")
    assert not isinstance(target, InvalidLogin)
    name, household = name.strip(), household.strip()
    if not 1 <= len(name) <= 200 or not 1 <= len(household) <= 200:
        return _dev_login_page(request, db, "Enter names of up to 200 characters.")
    user_id = auth.dev_user(db, name, household, is_admin=is_admin)
    return finish_login(request, db, settings, target, user_id)


@router.post("/logout", dependencies=FROM_THIS_SITE)
def logout(request: Request, db: Db) -> Response:
    if token := request.cookies.get(SESSION_COOKIE):
        auth.sign_out(db, token)
    response = RedirectResponse("/login", status.HTTP_303_SEE_OTHER)
    response.delete_cookie(SESSION_COOKIE, httponly=True, samesite="lax")
    return response


@router.get("/")
def home(
    request: Request,
    db: Db,
    session: WebSession,
    q: str = "",
    low: bool = False,
    location: UUID | None = None,
) -> Response:
    """Search, low stock or one location. Search comes first, because it covers everything."""
    everything = stock.get_stock(db, session.household_id)
    names = {place.id: place.name for place in everything.locations}
    query = q.strip()
    parents = everything.parents
    if query:
        parents = stock.search_parents(db, session.household_id, query)
    elif low:
        parents = [parent for parent in parents if parent.is_low]
    elif location is not None:
        if location not in names:
            raise TinkeeperError(ErrorCode.NOT_FOUND, "This location does not exist")
        parents = [parent for parent in parents if location in parent.location_ids]
    stocked = {place for parent in everything.parents for place in parent.location_ids}
    context: dict[str, object] = {
        "stock": everything,
        "parents": parents,
        "names": names,
        "query": query,
        "low": low and not query,
        "location": None if query or low else location,
        "low_count": sum(parent.is_low for parent in everything.parents),
        "filters": [p for p in everything.locations if p.id in stocked or p.id == location],
        "use_soon": [
            (lot, presentation.draw(_one(lot.product_id, lot.shape))) for lot in everything.use_soon
        ],
        "today": today(),
    }
    return _page(request, "home.html", context, session=session)


@router.get("/parents/{parent_id}")
def parent_page(request: Request, db: Db, session: WebSession, parent_id: UUID) -> Response:
    detail = stock.get_parent(db, session.household_id, parent_id)
    in_parent = events.c.product_id.in_([product.id for product in detail.products])
    context: dict[str, object] = {
        "parent": detail.parent,
        "products": [_product_view(product) for product in detail.products],
        "total_size": presentation.total_size(detail.products),
        "names": {place.id: place.name for place in admin.list_locations(db, session.household_id)},
        "changes": stock.find_events(db, session.household_id, in_parent, LATEST_CHANGES),
        "today": today(),
    }
    return _page(request, "parent.html", context, session=session)


@router.get("/history")
def history_page(
    request: Request, db: Db, session: WebSession, before: UUID | None = None
) -> Response:
    history = stock.get_history(db, session.household_id, before, HISTORY_PAGE)
    context: dict[str, object] = {
        "days": presentation.by_day(history.events),
        "next_before": history.next_before,
        "is_newest": before is None,
    }
    return _page(request, "history.html", context, session=session)


def _one(product_id: UUID, shape: PackageShape) -> Package:
    return Package(product_id=product_id, shape=shape, count=1)


def _product_view(product: Product) -> dict[str, object]:
    shape = product.info.shape or PackageShape.OTHER
    return {
        "name": stock.full_name(product),
        "size": product.info.size,
        "count": product.count,
        "lots": product.lots,
        "drawing": presentation.draw(_one(product.id, shape)),
    }


# Settings


@router.get("/settings")
def settings_page(
    request: Request, db: Db, settings: AppSettings, session: WebAdmin, done: str = ""
) -> Response:
    return _settings_page(request, db, settings, session, done=DONE.get(done))


@router.post("/settings/locations", dependencies=FROM_THIS_SITE)
def add_location(
    request: Request,
    db: Db,
    settings: AppSettings,
    session: WebAdmin,
    name: Annotated[str, Form()] = "",
) -> Response:
    try:
        stock.create_location(db, session.household_id, _location(uuid4(), name))
    except TinkeeperError as error:
        return _settings_page(request, db, settings, session, _Problem(error, None, name))
    return _done("location-added")


@router.post("/settings/locations/{location_id}", dependencies=FROM_THIS_SITE)
def rename_location(
    request: Request,
    db: Db,
    settings: AppSettings,
    session: WebAdmin,
    location_id: UUID,
    name: Annotated[str, Form()] = "",
) -> Response:
    try:
        admin.rename_location(
            db, session.household_id, location_id, _location(location_id, name).name
        )
    except TinkeeperError as error:
        if error.code == ErrorCode.NOT_FOUND:
            raise
        return _settings_page(request, db, settings, session, _Problem(error, location_id, name))
    return _done("location-renamed")


@router.post("/settings/locations/{location_id}/delete", dependencies=FROM_THIS_SITE)
def delete_location(
    request: Request, db: Db, settings: AppSettings, session: WebAdmin, location_id: UUID
) -> Response:
    try:
        admin.delete_location(db, session.household_id, location_id)
    except admin.LocationInUse as error:
        return _settings_page(request, db, settings, session, _Problem(error))
    return _done("location-deleted")


@router.post("/settings/users/{user_id}/end-sessions", dependencies=FROM_THIS_SITE)
def end_sessions(db: Db, session: WebAdmin, user_id: UUID) -> Response:
    admin.end_sessions(db, session.household_id, user_id)
    return _done("sessions-ended")


@router.post("/settings/open-food-facts/update", dependencies=FROM_THIS_SITE)
def update_open_food_facts(request: Request, session: WebAdmin) -> Response:
    updater = cast(offcopy.Updater | None, request.app.state.updater)
    if updater is None:
        raise HTTPException(status.HTTP_409_CONFLICT, "The local copy is switched off.")
    updater.request()
    return _done("update-started")


@dataclass(frozen=True)
class _Problem:
    """Why a location was not changed, and what was typed, so that it can be corrected."""

    error: TinkeeperError | admin.LocationInUse
    location_id: UUID | None = None
    typed: str | None = None


def _location(location_id: UUID, name: str) -> LocationCreate:
    try:
        return LocationCreate(id=location_id, name=name)
    except ValidationError:
        message = "Enter a name of up to 200 characters."
        raise TinkeeperError(ErrorCode.INVALID_REQUEST, message) from None


def _done(key: str) -> Response:
    """Redirect, so that reloading does not send the form again."""
    return RedirectResponse(f"/settings?done={key}", status.HTTP_303_SEE_OTHER)


def _settings_page(
    request: Request,
    db: Connection,
    settings: Settings,
    session: SignedIn,
    problem: _Problem | None = None,
    done: str | None = None,
) -> Response:
    context: dict[str, object] = {
        "locations": admin.list_locations(db, session.household_id),
        "users": admin.list_users(db, session.household_id),
        "admin_groups": sorted(settings.oidc_admin_groups),
        "dev_login": settings.dev_login,
        "copy": offcopy.read_status(settings) if settings.openfoodfacts_copy else None,
        "next_update": offcopy.next_update,
        "record_count": admin.count_source_records(db),
        "problem": problem,
        "done": done,
    }
    status_code = 200
    if problem is not None:
        error = problem.error
        status_code = error.status if isinstance(error, TinkeeperError) else 409
    return _page(request, "settings.html", context, status_code, session)


# Icons


def _icon(name: str, media_type: str) -> None:
    def icon() -> FileResponse:
        headers = {"Cache-Control": "public, max-age=86400"}
        return FileResponse(ICONS / name, media_type=media_type, headers=headers)

    router.add_api_route(f"/{name}", icon, methods=["GET"])


for _name, _media_type in ICON_TYPES.items():
    _icon(_name, _media_type)


# Errors


def is_page(request: Request) -> bool:
    """Whether errors are shown as a page. The API has its own format."""
    return not request.url.path.startswith("/api/")


def error_page(request: Request, status_code: int, message: str) -> Response:
    if status_code == status.HTTP_401_UNAUTHORIZED:
        return RedirectResponse(
            "/login", status.HTTP_303_SEE_OTHER, headers={"Cache-Control": "no-store"}
        )
    context: dict[str, object] = {"message": message, "link_home": True}
    return _page(request, "message.html", context, status_code)


def _login_problem(
    request: Request, settings: Settings, target: AppLogin | InvalidLogin | None
) -> Response | None:
    if not settings.dev_login and settings.oidc_issuer is None:
        message = "Login is not configured on this server."
        return _page(request, "message.html", {"message": message}, 503)
    if isinstance(target, InvalidLogin):
        message = "This login link is not valid. Start again from the app."
        return _page(request, "message.html", {"message": message}, 400)
    return None


def _login_page(
    request: Request,
    settings: Settings,
    message: str | None = None,
    attempt: LoginAttempt | None = None,
    status_code: int | None = None,
) -> Response:
    """With a message if signing in did not work. Trying again still leads back to the app."""
    app = _app_login(attempt) if attempt else None
    query = (
        {"client": "app", "state": app.state, "code_challenge": app.code_challenge} if app else {}
    )
    context: dict[str, object] = {
        "message": message,
        "provider": settings.oidc_name,
        "query": f"?{urlencode(query)}" if query else "",
    }
    return _page(request, "login.html", context, status_code or (400 if message else 200))


def _dev_login_page(request: Request, db: Connection, error: str | None = None) -> Response:
    context: dict[str, object] = {"error": error, "households": household_names(db) or ["Home"]}
    return _page(request, "dev_login.html", context, 422 if error else 200)


def _page(
    request: Request,
    template: str,
    context: dict[str, object],
    status_code: int = 200,
    session: SignedIn | None = None,
) -> Response:
    headers = {
        "Cache-Control": "no-store",
        # No form-action: it would also block the redirect to the app.
        "Content-Security-Policy": "default-src 'none'; style-src 'self'; img-src 'self'; "
        "manifest-src 'self'; base-uri 'none'; frame-ancestors 'none'",
    }
    context = {"user": session.user if session else None, **context}
    return templates.TemplateResponse(request, template, context, status_code, headers)

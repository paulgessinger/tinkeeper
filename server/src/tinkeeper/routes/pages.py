"""What all web pages have in common."""

import hashlib
from collections.abc import Sequence
from functools import lru_cache
from pathlib import Path
from typing import Annotated, Any, cast
from urllib.parse import urlencode, urlsplit
from uuid import UUID, uuid4

from fastapi import Depends, HTTPException, Query, Request, Response, status
from fastapi.responses import RedirectResponse
from fastapi.staticfiles import StaticFiles
from fastapi.templating import Jinja2Templates
from pydantic import TypeAdapter, ValidationError
from sqlalchemy import Connection
from starlette.middleware.gzip import GZipMiddleware
from starlette.types import ASGIApp, Scope

from tinkeeper import presentation, stock
from tinkeeper.auth import SignedIn
from tinkeeper.clock import local
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.models import Event, Name
from tinkeeper.schema import events

DONE = {
    "location-added": "The location was added.",
    "location-renamed": "The location was renamed.",
    "location-deleted": "The location was deleted.",
    "update-started": "The update was started. It can take a few minutes.",
    "sessions-ended": "All sessions of this user were ended.",
    "imported": "Everything in the file is in this household now.",
    "household-renamed": "The household was renamed.",
    "household-deleted": "The household was deleted.",
    "role-changed": "The role was changed.",
    "user-removed": "The member was removed.",
    "invite-withdrawn": "The link was withdrawn.",
    "name-changed": "Your name was changed.",
    "passkey-added": "The passkey was added.",
    "passkey-removed": "The passkey was removed.",
    "session-ended": "The session was ended.",
    "product-created": "The product was created.",
    "scan-discarded": "The scan was discarded.",
    "scans-discarded": "The scans were discarded.",
    "parent-changed": "The parent product was changed.",
    "parents-merged": "The parent products were merged.",
    "parent-deleted": "The parent product was deleted.",
    "product-changed": "The product was changed.",
    "product-deleted": "The product was deleted.",
    "products-deleted": "What was selected was deleted.",
    "barcode-saved": "The barcode was saved.",
    "barcode-not-looked-up": "The barcode was saved, but Open Food Facts did not answer. "
    "Add it again later to look it up.",
    "barcode-removed": "The barcode was removed.",
}
"""Messages after a redirect. The address only holds the key, so nobody can make up others."""

STATIC = Path(__file__).parents[1] / "static"


def static_file(name: str) -> str:
    """Its address, which changes with its content, so that browsers can keep it for good."""
    return f"/static/{name}?v={_version(name, (STATIC / name).stat().st_mtime_ns)}"


@lru_cache(maxsize=64)
def _version(name: str, changed: int) -> str:
    """``changed`` is only there to read a file again while somebody works on it."""
    return hashlib.sha256((STATIC / name).read_bytes()).hexdigest()[:12]


class Static(StaticFiles):
    """The files that are the same for everyone."""

    async def get_response(self, path: str, scope: Scope) -> Response:
        response = await super().get_response(path, scope)
        if scope["query_string"]:  # From static_file
            response.headers["Cache-Control"] = "public, max-age=31536000, immutable"
        return response


def static_files() -> ASGIApp:
    """Compressed, unlike the pages. Those show what somebody typed next to what the household
    has, and how well that compresses would tell a listener whether the two are the same."""
    return GZipMiddleware(Static(directory=STATIC), compresslevel=6)


templates = Jinja2Templates(directory=Path(__file__).parents[1] / "templates")
cast(dict[str, Any], templates.env.globals).update(
    new_id=uuid4,
    static_file=static_file,
)
cast(dict[str, Any], templates.env.filters).update(
    day=presentation.day,
    past_day=presentation.past_day,
    full_date=presentation.full_date,
    local=local,
    size=presentation.size,
    weight=presentation.weight,
    shows_total=presentation.shows_total,
    part=presentation.part,
    left=presentation.left,
    minimum=presentation.minimum,
    describe=presentation.describe,
    shelf=presentation.shelf,
    shape_name=presentation.shape_name,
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


FROM_THIS_SITE = [Depends(_same_origin)]
"""Every route that changes something needs this."""

_name: TypeAdapter[str] = TypeAdapter(Name)


def clean_name(typed: str) -> str:
    try:
        return _name.validate_python(typed)
    except ValidationError:
        message = "Enter a name of up to 200 characters."
        raise TinkeeperError(ErrorCode.INVALID_REQUEST, message) from None


def go(path: str, done: str | None = None) -> Response:
    """Redirect, so that reloading does not send the form again."""
    return RedirectResponse(f"{path}?done={done}" if done else path, status.HTTP_303_SEE_OTHER)


def go_changed(path: str, *event_ids: UUID) -> Response:
    """Redirect to a page that says what was changed, with a button to undo it."""
    query = urlencode([("changed", event_id) for event_id in event_ids])
    return RedirectResponse(f"{path}?{query}", status.HTTP_303_SEE_OTHER)


type Changed = Annotated[list[UUID], Query(default_factory=list, max_length=1000)]
"""The events that ``go_changed`` says."""


def confirmed(db: Connection, household_id: UUID, changed: Sequence[UUID]) -> list[Event]:
    if not changed:
        return []
    return stock.find_events(db, household_id, events.c.id.in_(changed), len(changed))


def is_page(request: Request) -> bool:
    """Whether errors are shown as a page. The API has its own format."""
    return not request.url.path.startswith("/api/")


def error_page(request: Request, status_code: int, message: str) -> Response:
    if status_code == status.HTTP_401_UNAUTHORIZED:
        return RedirectResponse(
            "/login", status.HTTP_303_SEE_OTHER, headers={"Cache-Control": "no-store"}
        )
    context: dict[str, object] = {"message": message, "link_home": True}
    return page(request, "message.html", context, status_code)


def page(
    request: Request,
    template: str,
    context: dict[str, object],
    status_code: int = 200,
    session: SignedIn | None = None,
    *,
    has_script: bool = False,
    scans: bool = False,
) -> Response:
    """Pages for somebody who is signed in have ``app.js``, ``has_script`` is about the one for
    passkeys and links. Only with ``scans`` may a page run WebAssembly and send something from a
    script."""
    scripts = "script-src 'self'; " if has_script or session else ""
    if scans:
        scripts = "script-src 'self' 'wasm-unsafe-eval'; connect-src 'self'; "
    headers = {
        "Cache-Control": "no-store",
        # No form-action: it would also block the redirect to the app.
        "Content-Security-Policy": f"default-src 'none'; {scripts}style-src 'self'; "
        "img-src 'self'; manifest-src 'self'; base-uri 'none'; frame-ancestors 'none'",
    }
    context = {
        "user": session.user if session else None,
        "is_server_admin": session is not None and session.is_server_admin,
        "has_script": has_script,
        **context,
    }
    return templates.TemplateResponse(request, template, context, status_code, headers)


def link_page(
    request: Request, session: SignedIn, link: str, about: str, lifetime: str, back: str
) -> Response:
    """Shows a new link. This is the only time, because only its hash is stored."""
    context: dict[str, object] = {"link": link, "about": about, "lifetime": lifetime, "back": back}
    return page(request, "link.html", context, session=session, has_script=True)

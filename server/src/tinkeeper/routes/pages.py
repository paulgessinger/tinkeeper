"""What all web pages have in common."""

import hashlib
from pathlib import Path
from typing import Any, cast
from urllib.parse import urlsplit
from uuid import UUID, uuid4

from fastapi import Depends, HTTPException, Request, Response, status
from fastapi.responses import RedirectResponse
from fastapi.templating import Jinja2Templates
from pydantic import TypeAdapter, ValidationError

from tinkeeper import presentation
from tinkeeper.auth import SignedIn
from tinkeeper.clock import local
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.models import Name

DONE = {
    "location-added": "The location was added.",
    "location-renamed": "The location was renamed.",
    "location-deleted": "The location was deleted.",
    "update-started": "The update was started. It can take a few minutes.",
    "sessions-ended": "All sessions of this user were ended.",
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
    """Its address, which changes with its content. Browsers keep the files for a while without
    asking, so after an update a page would otherwise be shown with the old style."""
    version = hashlib.sha256((STATIC / name).read_bytes()).hexdigest()[:12]
    return f"/static/{name}?v={version}"


templates = Jinja2Templates(directory=Path(__file__).parents[1] / "templates")
cast(dict[str, Any], templates.env.globals).update(
    shapes=presentation.PACKAGES["shapes"],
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
    minimum=presentation.minimum,
    describe=presentation.describe,
    shelf=presentation.shelf,
    shape_name=presentation.shape_name,
    drawings_in=presentation.drawings_in,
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


def go_changed(path: str, event_id: UUID) -> Response:
    """Redirect to a page that says what was changed, with a button to undo it."""
    return RedirectResponse(f"{path}?changed={event_id}", status.HTTP_303_SEE_OTHER)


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
) -> Response:
    scripts = "script-src 'self'; " if has_script else ""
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

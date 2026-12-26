"""Web pages that show the stock, and the settings: the locations are for everyone, the rest is only
for administrators of the household."""

import hashlib
import os
from collections.abc import Sequence
from dataclasses import dataclass
from pathlib import Path
from typing import Annotated, BinaryIO, Literal
from uuid import UUID, uuid4

from fastapi import APIRouter, Form, Request, Response
from fastapi.concurrency import run_in_threadpool
from fastapi.responses import FileResponse, StreamingResponse
from sqlalchemy import Connection
from starlette.datastructures import UploadFile
from starlette.types import Receive, Scope, Send

from tinkeeper import (
    admin,
    households,
    invites,
    presentation,
    products,
    rules,
    stock,
    transfer,
)
from tinkeeper.auth import RecentAdmin, SignedIn, WebAdmin, WebSession
from tinkeeper.clock import today
from tinkeeper.config import Settings
from tinkeeper.deps import AppSettings, Db
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.invites import Creator
from tinkeeper.models import (
    LocationCreate,
    Package,
    PackageLook,
    PackageShape,
    ParentSummary,
    Product,
)
from tinkeeper.routes.pages import (
    DONE,
    FROM_THIS_SITE,
    Changed,
    clean_name,
    confirmed,
    go,
    link_page,
    page,
    static_file,
    templates,
)
from tinkeeper.schema import events

HISTORY_PAGE = 50
LATEST_CHANGES = 5

IMPORT = "/settings/import"
IMPORT_LIMIT = 20_000_000
"""About 60,000 changes"""
IMPORT_SECONDS = 120.0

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

router = APIRouter(include_in_schema=False)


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
            (lot, presentation.draw(_one(lot.product_id, lot.shape, lot.look)))
            for lot in everything.use_soon
        ],
        "today": today(),
    }
    return page(request, "home.html", context, session=session)


@router.get("/parents/{parent_id}")
def parent_page(
    request: Request,
    db: Db,
    session: WebSession,
    parent_id: UUID,
    changed: Changed,
    done: str = "",
) -> Response:
    return show_parent(request, db, session, parent_id, changed=changed, done=DONE.get(done))


def show_parent(
    request: Request,
    db: Connection,
    session: SignedIn,
    parent_id: UUID,
    problem: TinkeeperError | None = None,
    changed: Sequence[UUID] = (),
    done: str | None = None,
) -> Response:
    """``changed`` are the events to confirm, ``problem`` why something was not changed."""
    detail = stock.get_parent(db, session.household_id, parent_id)
    in_parent = events.c.product_id.in_([product.id for product in detail.products])
    context: dict[str, object] = {
        "parent": detail.parent,
        "products": [_product_view(product, detail.parent) for product in detail.products],
        "names": {place.id: place.name for place in admin.list_locations(db, session.household_id)},
        "changes": stock.find_events(db, session.household_id, in_parent, LATEST_CHANGES),
        "today": today(),
        "changed": confirmed(db, session.household_id, changed),
        "problem": problem.message if problem else None,
        "done": done,
    }
    return page(request, "parent.html", context, problem.status if problem else 200, session)


@router.get("/history")
def history_page(
    request: Request,
    db: Db,
    session: WebSession,
    changed: Changed,
    before: UUID | None = None,
) -> Response:
    return show_history(request, db, session, before, changed)


def show_history(
    request: Request,
    db: Connection,
    session: SignedIn,
    before: UUID | None = None,
    changed: Sequence[UUID] = (),
    problem: TinkeeperError | None = None,
) -> Response:
    history = stock.get_history(db, session.household_id, before, HISTORY_PAGE)
    context: dict[str, object] = {
        "days": presentation.by_day(history.events),
        "next_before": history.next_before,
        "is_newest": before is None,
        "existing": set(products.all_product_ids(db, session.household_id)),
        "changed": confirmed(db, session.household_id, changed),
        "problem": problem.message if problem else None,
    }
    return page(request, "history.html", context, problem.status if problem else 200, session)


def _one(product_id: UUID, shape: PackageShape, look: PackageLook | None) -> Package:
    return Package(product_id=product_id, shape=shape, look=look, count=1)


def _product_view(product: Product, parent: ParentSummary) -> dict[str, object]:
    asking = {lot.id for lot in product.lots if presentation.asks_how_much(lot, product, parent)}
    return {
        "id": product.id,
        "name": stock.full_name(product),
        "size": product.info.size,
        "count": product.count,
        "lots": product.lots,
        "asking": asking,
        "drawing": presentation.draw(presentation.one(product)),
    }


# Settings


@router.get("/settings")
def settings_page(
    request: Request, db: Db, settings: AppSettings, session: WebSession, done: str = ""
) -> Response:
    return _settings_page(request, db, settings, session, done=DONE.get(done))


@router.post("/settings/name", dependencies=FROM_THIS_SITE)
def rename_household(
    request: Request,
    db: Db,
    settings: AppSettings,
    session: WebAdmin,
    name: Annotated[str, Form()] = "",
) -> Response:
    try:
        households.rename_household(db, session.household_id, clean_name(name))
    except TinkeeperError as error:
        problem = Problem(error, "household", None, name)
        return _settings_page(request, db, settings, session, problem)
    return go("/settings", "household-renamed")


@router.post("/settings/locations", dependencies=FROM_THIS_SITE)
def add_location(
    request: Request,
    db: Db,
    settings: AppSettings,
    session: WebSession,
    name: Annotated[str, Form()] = "",
) -> Response:
    try:
        location = LocationCreate(id=uuid4(), name=clean_name(name))
        stock.create_location(db, session.household_id, location)
    except TinkeeperError as error:
        problem = Problem(error, "location", None, name)
        return _settings_page(request, db, settings, session, problem)
    return go("/settings", "location-added")


@router.post("/settings/locations/{location_id}", dependencies=FROM_THIS_SITE)
def rename_location(
    request: Request,
    db: Db,
    settings: AppSettings,
    session: WebSession,
    location_id: UUID,
    name: Annotated[str, Form()] = "",
) -> Response:
    try:
        admin.rename_location(db, session.household_id, location_id, clean_name(name))
    except TinkeeperError as error:
        if error.code == ErrorCode.NOT_FOUND:
            raise
        problem = Problem(error, "location", location_id, name)
        return _settings_page(request, db, settings, session, problem)
    return go("/settings", "location-renamed")


@router.post("/settings/locations/{location_id}/delete", dependencies=FROM_THIS_SITE)
def delete_location(
    request: Request, db: Db, settings: AppSettings, session: WebSession, location_id: UUID
) -> Response:
    try:
        admin.delete_location(db, session.household_id, location_id)
    except (admin.LocationInUse, TinkeeperError) as error:
        if isinstance(error, TinkeeperError) and error.code != ErrorCode.LAST_LOCATION:
            raise
        return _settings_page(request, db, settings, session, Problem(error, "location"))
    return go("/settings", "location-deleted")


@router.get("/settings/export")
def export_household(db: Db, settings: AppSettings, session: WebSession) -> Response:
    """For everyone, as all of it can be seen in the app."""
    file = transfer.export(db, settings, session.household_id)
    name = f"tinkeeper-{today().isoformat()}.json"
    return OpenFileResponse(file, name)


class OpenFileResponse(StreamingResponse):
    """Sends a JSON file that has no path, and closes it, also if the browser stops reading."""

    def __init__(self, file: BinaryIO, name: str):
        headers = {
            "Content-Disposition": f'attachment; filename="{name}"',
            "Cache-Control": "no-store",
            "Content-Length": str(os.fstat(file.fileno()).st_size),
        }
        parts = iter(lambda: file.read(64 * 1024), b"")
        super().__init__(parts, media_type="application/json", headers=headers)
        self.file = file

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        with self.file:
            await super().__call__(scope, receive, send)


@router.post(IMPORT, dependencies=FROM_THIS_SITE)
async def import_household(
    request: Request, db: Db, settings: AppSettings, session: WebAdmin
) -> Response:
    """The form is not among the arguments, so that the file is only read once it is known that an
    administrator sends it. That is why it may be larger than other forms."""
    async with request.form(max_files=1, max_fields=10) as form:
        return await run_in_threadpool(
            _import, request, db, settings, session, form.get("file"), form.get("id")
        )


def _import(
    request: Request,
    db: Connection,
    settings: Settings,
    session: SignedIn,
    file: UploadFile | str | None,
    form_id: UploadFile | str | None,
) -> Response:
    try:
        if not isinstance(file, UploadFile) or not file.filename:
            raise TinkeeperError(ErrorCode.INVALID_REQUEST, "Choose a file first.")
        try:
            this = UUID(str(form_id))
        except ValueError:
            message = "This form is not valid."
            raise TinkeeperError(ErrorCode.INVALID_REQUEST, message) from None
        transfer.import_file(db, settings, session.household_id, session.user.id, file.file, this)
    except TinkeeperError as error:
        return _settings_page(request, db, settings, session, Problem(error, "import"))
    return go("/settings", "imported")


@router.post("/settings/users/{user_id}/end-sessions", dependencies=FROM_THIS_SITE)
def end_sessions(db: Db, session: WebAdmin, user_id: UUID) -> Response:
    admin.end_sessions(db, session.household_id, user_id)
    return go("/settings", "sessions-ended")


@router.post("/settings/users/{user_id}/role", dependencies=FROM_THIS_SITE)
def change_role(
    request: Request,
    db: Db,
    settings: AppSettings,
    session: RecentAdmin,
    user_id: UUID,
    is_admin: Annotated[bool, Form()] = False,
) -> Response:
    try:
        admin.set_admin(db, session.household_id, user_id, is_admin, by=session.user.id)
    except TinkeeperError as error:
        if error.code != ErrorCode.INVALID_REQUEST:
            raise
        return _settings_page(request, db, settings, session, Problem(error, "member"))
    return go("/settings", "role-changed")


@router.get("/settings/users/{user_id}/remove")
def confirm_removal(request: Request, db: Db, session: RecentAdmin, user_id: UUID) -> Response:
    users = admin.list_users(db, session.household_id)
    access = next((access for access in users if access.user.id == user_id), None)
    if access is None:
        raise TinkeeperError(ErrorCode.NOT_FOUND, "This user does not exist")
    return page(request, "remove_user.html", {"member": access.user}, session=session)


@router.post("/settings/users/{user_id}/remove", dependencies=FROM_THIS_SITE)
def remove_user(
    request: Request, db: Db, settings: AppSettings, session: RecentAdmin, user_id: UUID
) -> Response:
    try:
        admin.remove_user(db, session.household_id, user_id, by=session.user.id)
    except TinkeeperError as error:
        if error.code != ErrorCode.INVALID_REQUEST:
            raise
        return _settings_page(request, db, settings, session, Problem(error, "member"))
    return go("/settings", "user-removed")


@router.post("/settings/users/{user_id}/recover", dependencies=FROM_THIS_SITE)
def recover_user(
    request: Request, db: Db, settings: AppSettings, session: RecentAdmin, user_id: UUID
) -> Response:
    link = invites.recover(db, settings, session.household_id, user_id, Creator(session.user))
    about = "to create a new passkey for someone who cannot sign in any more"
    return link_page(request, session, link, about, "24 hours", "/settings")


@router.post("/settings/invites", dependencies=FROM_THIS_SITE)
def invite_member(
    request: Request, db: Db, settings: AppSettings, session: RecentAdmin
) -> Response:
    link = invites.invite_to_join(db, settings, session.household_id, Creator(session.user))
    about = "to join this household. Whoever opens it sees everything in it"
    return link_page(request, session, link, about, "7 days", "/settings")


@router.post("/settings/invites/{invite_id}/delete", dependencies=FROM_THIS_SITE)
def withdraw_invite(db: Db, session: WebAdmin, invite_id: UUID) -> Response:
    invites.withdraw(db, session.household_id, invite_id)
    return go("/settings", "invite-withdrawn")


@dataclass(frozen=True)
class Problem:
    """Why something was not changed, and what was typed, so that it can be corrected."""

    error: TinkeeperError | admin.LocationInUse
    about: Literal["household", "location", "member", "import"]
    location_id: UUID | None = None
    typed: str | None = None


def _settings_page(
    request: Request,
    db: Connection,
    settings: Settings,
    session: SignedIn,
    problem: Problem | None = None,
    done: str | None = None,
) -> Response:
    context: dict[str, object] = {
        "locations": admin.list_locations(db, session.household_id),
        "problem": problem,
        "done": done,
    }
    if session.user.is_admin:
        context |= {
            "is_empty": rules.household(db, session.household_id).is_empty(),
            "household": households.household_name(db, session.household_id),
            "users": admin.list_users(db, session.household_id),
            "invites": invites.open_invites(db, session.household_id),
            "can_invite": settings.public_url is not None,
            "dev_login": settings.dev_login,
        }
    status_code = 200
    if problem is not None:
        error = problem.error
        status_code = error.status if isinstance(error, TinkeeperError) else 409
    return page(request, "settings.html", context, status_code, session)


# Without a connection


@router.get("/offline")
def offline_page(request: Request, session: WebSession) -> Response:
    """Browsers keep it and show it to anyone, so it says nothing about who is signed in."""
    return page(request, "offline.html", {})


@router.get("/service-worker.js")
def service_worker(request: Request, session: WebSession) -> Response:
    """Browsers ask for it again and again, and install it if anything in it is different."""
    files = [static_file("style.css"), static_file("phone.css"), static_file("packages.css")]
    version = hashlib.sha256(bytes(offline_page(request, session).body)).hexdigest()[:12]
    return templates.TemplateResponse(
        request,
        "service-worker.js",
        {"version": version, "files": files},
        headers={"Cache-Control": "no-cache"},
        media_type="text/javascript",
    )


# Icons


def _icon(name: str, media_type: str) -> None:
    def icon() -> FileResponse:
        headers = {"Cache-Control": "public, max-age=86400"}
        return FileResponse(ICONS / name, media_type=media_type, headers=headers)

    router.add_api_route(f"/{name}", icon, methods=["GET"])


for _name, _media_type in ICON_TYPES.items():
    _icon(_name, _media_type)

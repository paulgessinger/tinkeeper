"""Pages for the administrator of the server.

Only here can a request name a household other than the one of the session. There is no page
with the stock of another household, on purpose.
"""

from typing import Annotated, cast
from uuid import UUID

from fastapi import APIRouter, Form, HTTPException, Request, Response, status
from sqlalchemy import Connection

from tinkeeper import admin, invites, offcopy
from tinkeeper.auth import ServerAdmin, SignedIn
from tinkeeper.deps import AppSettings, Db
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.invites import Creator
from tinkeeper.routes.pages import DONE, FROM_THIS_SITE, clean_name, go, link_page, page

router = APIRouter(prefix="/server", include_in_schema=False)


@router.get("")
def server_page(
    request: Request, db: Db, settings: AppSettings, session: ServerAdmin, done: str = ""
) -> Response:
    context: dict[str, object] = {
        "households": admin.list_households(db),
        "invites": invites.open_household_invites(db),
        "can_invite": settings.public_url is not None,
        "copy": offcopy.read_status(settings) if settings.openfoodfacts_copy else None,
        "next_update": offcopy.next_update,
        "can_ask_api": settings.openfoodfacts_contact is not None,
        "record_count": admin.count_source_records(db),
        "done": DONE.get(done),
    }
    return page(request, "server.html", context, session=session)


@router.post("/invites", dependencies=FROM_THIS_SITE)
def invite_household(
    request: Request, db: Db, settings: AppSettings, session: ServerAdmin
) -> Response:
    link = invites.invite_to_new_household(
        db, settings, Creator(session.user, as_server_admin=True)
    )
    about = "for a new household. Whoever opens it gives the household its name"
    return link_page(request, session, link, about, "7 days", "/server")


@router.post("/invites/{invite_id}/delete", dependencies=FROM_THIS_SITE)
def withdraw_invite(db: Db, session: ServerAdmin, invite_id: UUID) -> Response:
    invites.withdraw_household_invite(db, invite_id)
    return go("/server", "invite-withdrawn")


@router.get("/households/{household_id}")
def household_page(
    request: Request, db: Db, settings: AppSettings, session: ServerAdmin, household_id: UUID
) -> Response:
    return _household_page(request, db, settings.public_url is not None, session, household_id)


@router.post("/households/{household_id}/users/{user_id}/recover", dependencies=FROM_THIS_SITE)
def recover_user(
    request: Request,
    db: Db,
    settings: AppSettings,
    session: ServerAdmin,
    household_id: UUID,
    user_id: UUID,
) -> Response:
    link = invites.recover(
        db, settings, household_id, user_id, Creator(session.user, as_server_admin=True)
    )
    back = f"/server/households/{household_id}"
    about = "to create a new passkey for someone who cannot sign in any more"
    return link_page(request, session, link, about, "24 hours", back)


@router.post("/households/{household_id}/delete", dependencies=FROM_THIS_SITE)
def delete_household(
    request: Request,
    db: Db,
    settings: AppSettings,
    session: ServerAdmin,
    household_id: UUID,
    name: Annotated[str, Form()] = "",
) -> Response:
    """The name has to be typed, because this cannot be undone."""
    can_invite = settings.public_url is not None
    household = _find(db, household_id)
    problem = None
    if household_id == session.household_id:
        problem = "This is your own household. You would lock yourself out."
    elif clean_name(name) != household.name:
        problem = "This is not the name of the household."
    if problem:
        return _household_page(request, db, can_invite, session, household_id, problem)
    try:
        admin.delete_household(db, household_id)
    except TinkeeperError as error:
        if error.code != ErrorCode.INVALID_REQUEST:
            raise
        return _household_page(request, db, can_invite, session, household_id, error.message)
    return go("/server", "household-deleted")


@router.post("/open-food-facts/update", dependencies=FROM_THIS_SITE)
def update_open_food_facts(request: Request, session: ServerAdmin) -> Response:
    updater = cast(offcopy.Updater | None, request.app.state.updater)
    if updater is None:
        raise HTTPException(status.HTTP_409_CONFLICT, "The local copy is switched off.")
    updater.request()
    return go("/server", "update-started")


def _find(db: Connection, household_id: UUID) -> admin.HouseholdSummary:
    for household in admin.list_households(db):
        if household.id == household_id:
            return household
    raise TinkeeperError(ErrorCode.NOT_FOUND, "This household does not exist")


def _household_page(
    request: Request,
    db: Connection,
    can_invite: bool,
    session: SignedIn,
    household_id: UUID,
    problem: str | None = None,
) -> Response:
    context: dict[str, object] = {
        "household": _find(db, household_id),
        "users": admin.list_users(db, household_id),
        "can_invite": can_invite,
        "is_own": household_id == session.household_id,
        "problem": problem,
    }
    return page(request, "household.html", context, 422 if problem else 200, session)

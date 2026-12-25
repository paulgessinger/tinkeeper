import logging
from collections.abc import AsyncGenerator
from contextlib import asynccontextmanager
from typing import cast

from fastapi import FastAPI, Request, Response
from fastapi.encoders import jsonable_encoder
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from starlette.exceptions import HTTPException

from tinkeeper import admin, auth, products
from tinkeeper.config import Settings
from tinkeeper.db import migrate, open_database
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.limits import Limit, LimitBody
from tinkeeper.models import ErrorDetail, ErrorResponse
from tinkeeper.offcopy import Updater
from tinkeeper.passkeys import Challenges
from tinkeeper.public import Attempts, PublicAddress
from tinkeeper.routes import account, api, changes, inbox, pages, scan, server, signin, web
from tinkeeper.routes import products as product_pages

log = logging.getLogger("uvicorn.error")


def create_app(settings: Settings) -> FastAPI:
    settings.data_dir.mkdir(parents=True, exist_ok=True)
    migrate(settings.database_path)

    app = build_app()
    app.add_middleware(PublicAddress, settings=settings)
    app.state.settings = settings
    engine = app.state.engine = open_database(settings.database_path)
    app.state.challenges = Challenges()
    app.state.attempts = Attempts()

    def refresh() -> None:
        with engine.connect() as db:
            products.refresh_records(db, settings)

    app.state.updater = Updater(settings, refresh) if settings.openfoodfacts_copy else None
    if settings.openfoodfacts_contact is None:
        log.warning(
            "The API of Open Food Facts is not asked about barcodes, because it needs a contact "
            "address. Set TINKEEPER_OPENFOODFACTS_CONTACT, see server/README.md."
        )
    if not settings.dev_login:
        with engine.connect() as db:
            auth.end_dev_sessions(db)
            if not admin.has_server_admin(db):
                log.warning("Nobody administers this server yet. Run `tinkeeper setup`.")
    return app


@asynccontextmanager
async def _lifespan(app: FastAPI) -> AsyncGenerator[None]:
    updater = cast(Updater | None, getattr(app.state, "updater", None))
    if updater:
        updater.start()
    yield
    if updater:
        updater.stop()


def build_app() -> FastAPI:
    """The routes alone, without settings or a database, to generate the API description."""
    # The description of the API is in api/openapi.json, not on the server.
    app = FastAPI(title="Tinkeeper", version="1", lifespan=_lifespan, openapi_url=None)
    larger = dict.fromkeys(product_pages.SELECTIONS, Limit(product_pages.SELECTION_LIMIT, 15))
    larger[web.IMPORT] = Limit(web.IMPORT_LIMIT, web.IMPORT_SECONDS)
    app.add_middleware(LimitBody, limit=32_000, seconds=15, larger=larger)
    app.include_router(api.router)
    for part in (signin, web, changes, product_pages, inbox, scan, account, server):
        app.include_router(part.router)
    app.mount("/static", pages.static_files())

    @app.exception_handler(TinkeeperError)
    def tinkeeper_error(request: Request, error: TinkeeperError) -> Response:
        return _error_response(request, error)

    @app.exception_handler(auth.ConfirmNeeded)
    def confirm_needed(request: Request, error: auth.ConfirmNeeded) -> Response:
        return pages.go(f"/confirm?then={error.then}")

    @app.exception_handler(RequestValidationError)
    def validation_error(request: Request, error: RequestValidationError) -> Response:
        if pages.is_page(request):
            if any(e["loc"][0] == "path" for e in error.errors()):
                return pages.error_page(request, 404, "This page does not exist.")
            return pages.error_page(request, 422, "This link or form is not valid.")
        problems = "; ".join(
            f"{'.'.join(str(part) for part in e['loc'])}: {e['msg']}" for e in error.errors()[:5]
        )
        return _error_response(request, TinkeeperError(ErrorCode.INVALID_REQUEST, problems[:1000]))

    @app.exception_handler(HTTPException)
    def http_error(request: Request, error: HTTPException) -> Response:
        if pages.is_page(request):
            message = "This page does not exist." if error.status_code == 404 else error.detail
            response = pages.error_page(request, error.status_code, message)
        else:
            missing = error.status_code == 404
            code = ErrorCode.NOT_FOUND if missing else ErrorCode.INVALID_REQUEST
            response = _json_error(code, error.detail, error.status_code)
        response.headers.update(error.headers or {})
        return response

    @app.exception_handler(Exception)
    def unexpected_error(request: Request, error: Exception) -> Response:
        if pages.is_page(request):
            return pages.error_page(request, 500, "Something went wrong on the server.")
        return _json_error(ErrorCode.INTERNAL, "Something went wrong on the server", 500)

    @app.get("/healthz", include_in_schema=False)
    def healthz() -> dict[str, str]:
        return {"status": "ok"}

    return app


def _error_response(request: Request, error: TinkeeperError) -> Response:
    if pages.is_page(request):
        return pages.error_page(request, error.status, error.message)
    return _json_error(error.code, error.message, error.status)


def _json_error(code: ErrorCode, message: str, status_code: int) -> Response:
    body = ErrorResponse(error=ErrorDetail(code=code, message=message))
    return JSONResponse(jsonable_encoder(body), status_code)

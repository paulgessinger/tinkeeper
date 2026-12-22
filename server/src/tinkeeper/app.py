from pathlib import Path

from fastapi import FastAPI, Request
from fastapi.encoders import jsonable_encoder
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from fastapi.staticfiles import StaticFiles

from tinkeeper import auth
from tinkeeper.config import Settings
from tinkeeper.db import migrate, open_database
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.limits import LimitBody
from tinkeeper.models import ErrorDetail, ErrorResponse
from tinkeeper.routes import api, web


def create_app(settings: Settings) -> FastAPI:
    settings.data_dir.mkdir(parents=True, exist_ok=True)
    migrate(settings.database_path)

    app = build_app()
    app.state.settings = settings
    engine = app.state.engine = open_database(settings.database_path)
    if not settings.dev_login:
        with engine.connect() as db:
            auth.end_dev_sessions(db)
    return app


def build_app() -> FastAPI:
    """The routes alone, without settings or a database, to generate the API description."""
    app = FastAPI(title="Tinkeeper", version="1")
    app.add_middleware(LimitBody, limit=1_000_000)
    app.include_router(api.router)
    app.include_router(web.router)
    app.mount("/static", StaticFiles(directory=Path(__file__).parent / "static"))

    @app.exception_handler(TinkeeperError)
    def tinkeeper_error(request: Request, error: TinkeeperError) -> JSONResponse:
        return _error_response(error)

    @app.exception_handler(RequestValidationError)
    def validation_error(request: Request, error: RequestValidationError) -> JSONResponse:
        problems = "; ".join(
            f"{'.'.join(str(part) for part in e['loc'])}: {e['msg']}" for e in error.errors()
        )
        return _error_response(TinkeeperError(ErrorCode.INVALID_REQUEST, problems))

    @app.exception_handler(NotImplementedError)
    def not_implemented(request: Request, error: NotImplementedError) -> JSONResponse:
        return _error_response(TinkeeperError(ErrorCode.NOT_IMPLEMENTED, "Not built yet"))

    @app.get("/healthz", include_in_schema=False)
    def healthz() -> dict[str, str]:
        return {"status": "ok"}

    return app


def _error_response(error: TinkeeperError) -> JSONResponse:
    body = ErrorResponse(error=ErrorDetail(code=error.code, message=error.message))
    return JSONResponse(jsonable_encoder(body), status_code=error.status)

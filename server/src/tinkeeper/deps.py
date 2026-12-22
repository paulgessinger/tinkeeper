from collections.abc import Generator
from typing import Annotated, cast

from fastapi import Depends, Request
from sqlalchemy import Connection, Engine

from tinkeeper.config import Settings


def get_settings(request: Request) -> Settings:
    return cast(Settings, request.app.state.settings)


type AppSettings = Annotated[Settings, Depends(get_settings)]


def get_db(request: Request) -> Generator[Connection]:
    engine = cast(Engine, request.app.state.engine)
    with engine.connect() as db:
        yield db


type Db = Annotated[Connection, Depends(get_db)]

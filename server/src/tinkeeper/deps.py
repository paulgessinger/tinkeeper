import sqlite3
from collections.abc import Generator
from typing import Annotated, cast

from fastapi import Depends, Request

from tinkeeper.config import Settings
from tinkeeper.db import connect


def get_settings(request: Request) -> Settings:
    return cast(Settings, request.app.state.settings)


type AppSettings = Annotated[Settings, Depends(get_settings)]


def get_db(settings: AppSettings) -> Generator[sqlite3.Connection]:
    db = connect(settings.database_path)
    try:
        yield db
    finally:
        db.close()


type Db = Annotated[sqlite3.Connection, Depends(get_db)]

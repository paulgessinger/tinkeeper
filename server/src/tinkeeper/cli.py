import json
import secrets
import signal
from collections.abc import Generator
from contextlib import contextmanager
from datetime import date
from pathlib import Path
from typing import Annotated

import typer
import uvicorn
from sqlalchemy import Connection, insert, select

from tinkeeper import auth, demo, offcopy
from tinkeeper.app import build_app, create_app
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import draft_migration, migrate, open_database, transaction
from tinkeeper.schema import parents, sessions, users

app = typer.Typer(no_args_is_help=True, help="Tinkeeper server")


@app.command()
def serve(
    host: Annotated[str, typer.Option(help="Address to listen on")] = "127.0.0.1",
    port: Annotated[int, typer.Option(help="Port to listen on")] = 8377,
) -> None:
    """Run the server."""
    uvicorn.run(create_app(Settings()), host=host, port=port)


@app.command()
def openapi(path: Annotated[Path, typer.Argument(help="File to write")]) -> None:
    """Write the API description."""
    path.write_text(json.dumps(build_app().openapi(), indent=2, ensure_ascii=False) + "\n", "utf-8")


@app.command()
def migration(message: Annotated[str, typer.Argument(help="What changed")]) -> None:
    """Draft a migration from the changes in schema.py. Check it before use."""
    draft_migration(message)


@app.command()
def update_openfoodfacts() -> None:
    """Update the local copy of Open Food Facts, or make it. The server does this by itself."""
    # The server ends it this way when it stops.
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    settings = Settings()
    try:
        offcopy.run_update(settings)
    except offcopy.AlreadyRunning:
        typer.echo("An update is running already", err=True)
        raise typer.Exit(1) from None
    except (offcopy.UpdateFailed, OSError) as error:
        typer.echo(f"Open Food Facts: {error}", err=True)
        raise typer.Exit(1) from None
    typer.echo(f"Open Food Facts: {offcopy.read_status(settings).count} products")


@app.command(name="demo")
def fill_demo() -> None:
    """Fill an empty database with the stock from the mockups."""
    settings = Settings()
    with _database(settings) as db, transaction(db):
        if db.execute(select(parents.c.id).limit(1)).first():
            typer.echo("There are parent products already, nothing changed", err=True)
            raise typer.Exit(1)
        demo.fill(db, date.today())
    typer.echo(f"Filled {settings.database_path}")


@app.command()
def dev_token() -> None:
    """Print an app session token. Needs the development login and the demo data."""
    settings = Settings()
    if not settings.dev_login:
        typer.echo("Set TINKEEPER_DEV_LOGIN=true to use this", err=True)
        raise typer.Exit(1)
    token = secrets.token_urlsafe(32)
    with _database(settings) as db, transaction(db):
        if db.execute(select(users.c.id).where(users.c.id == demo.USER_ID)).first() is None:
            typer.echo("Run `tinkeeper demo` first", err=True)
            raise typer.Exit(1)
        db.execute(
            insert(sessions).values(
                token_hash=auth.hash_secret(token),
                user_id=demo.USER_ID,
                kind="app",
                created_at=now(),
                expires_at=now() + settings.app_session_lifetime,
            )
        )
    typer.echo(token)


@contextmanager
def _database(settings: Settings) -> Generator[Connection]:
    settings.data_dir.mkdir(parents=True, exist_ok=True)
    migrate(settings.database_path)
    engine = open_database(settings.database_path)
    try:
        with engine.connect() as db:
            yield db
    finally:
        engine.dispose()

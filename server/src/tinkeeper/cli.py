import json
import secrets
from datetime import date
from pathlib import Path
from typing import Annotated

import typer
import uvicorn

from tinkeeper import auth, demo
from tinkeeper.app import build_app, create_app
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import connect, transaction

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


@app.command(name="demo")
def fill_demo() -> None:
    """Fill an empty database with the stock from the mockups."""
    settings = Settings()
    create_app(settings)
    db = connect(settings.database_path)
    with transaction(db):
        if db.execute("SELECT 1 FROM parents").fetchone():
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
    create_app(settings)
    db = connect(settings.database_path)
    token = secrets.token_urlsafe(32)
    with transaction(db):
        user = db.execute("SELECT id FROM users WHERE id = ?", (demo.USER_ID,)).fetchone()
        if user is None:
            typer.echo("Run `tinkeeper demo` first", err=True)
            raise typer.Exit(1)
        db.execute(
            "INSERT INTO sessions VALUES (?, ?, 'app', ?, ?)",
            (
                auth.hash_secret(token),
                demo.USER_ID,
                now().isoformat(),
                (now() + settings.app_session_lifetime).isoformat(),
            ),
        )
    typer.echo(token)

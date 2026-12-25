import json
import os
import shutil
import tempfile
from collections.abc import Generator
from contextlib import contextmanager
from datetime import date, timedelta
from pathlib import Path
from typing import Annotated
from uuid import UUID

import typer
import uvicorn
from sqlalchemy import Connection, select

from tinkeeper import admin, auth, demo, invites
from tinkeeper.app import build_app, create_app
from tinkeeper.config import Settings
from tinkeeper.db import back_up_daily, draft_migration, migrate, open_database, transaction
from tinkeeper.errors import TinkeeperError
from tinkeeper.schema import parents, users

app = typer.Typer(no_args_is_help=True, help="Tinkeeper server")


@app.command()
def serve(
    host: Annotated[str, typer.Option(help="Address to listen on")] = "127.0.0.1",
    port: Annotated[int, typer.Option(help="Port to listen on")] = 8377,
) -> None:
    """Run the server."""
    settings = Settings()
    if settings.dev_login and host not in ("127.0.0.1", "::1", "localhost"):
        # It lets anyone in, with all rights.
        typer.echo("The development login only works with --host 127.0.0.1", err=True)
        raise typer.Exit(1)
    server = create_app(settings)
    # Files that are uploaded are stored here until they were read. /tmp takes memory in the
    # container. They have no name, so nothing is left behind.
    tempfile.tempdir = str(settings.data_dir)
    uvicorn.run(
        server,
        host=host,
        port=port,
        server_header=False,
        # Together with the size of a request, this limits the memory.
        limit_concurrency=100,
        timeout_graceful_shutdown=10,
    )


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
    settings = Settings()
    importer = shutil.which(settings.openfoodfacts_importer)
    if importer is None:
        typer.echo(f"There is no {settings.openfoodfacts_importer}, see server/README.md", err=True)
        raise typer.Exit(1)
    # Takes the place of this process, which needs more memory than the import.
    os.execv(importer, [importer, *settings.openfoodfacts_command[1:]])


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
def backup(
    folder: Annotated[
        Path | None, typer.Option(help="Where to write it. By default `backups` with the data")
    ] = None,
    keep: Annotated[int, typer.Option(help="Days after which old ones are deleted", min=1)] = 14,
) -> None:
    """Back up the database of the households. This can be done while the server runs."""
    settings = Settings()
    if not settings.database_path.exists():
        typer.echo(f"There is no database at {settings.database_path}", err=True)
        raise typer.Exit(1)
    folder = folder or settings.data_dir / "backups"
    path = back_up_daily(settings.database_path, folder, date.today(), timedelta(days=keep))
    typer.echo(path)


@app.command()
def setup() -> None:
    """Print the link for the first administrator of the server. It works once, for 24 hours."""
    settings = Settings()
    with _database(settings) as db, _explained():
        typer.echo(invites.set_up(db, settings))


@app.command()
def server_admin(
    person: Annotated[str, typer.Argument(help="Name or id")],
    household: Annotated[str, typer.Option(help="Name or id of their household")],
    remove: Annotated[bool, typer.Option("--remove", help="Take the rights away")] = False,
) -> None:
    """Make someone an administrator of the server. Their passkeys are replaced by a new one."""
    settings = Settings()
    if not remove and settings.public_url is None:
        typer.echo("Links need the public address (TINKEEPER_PUBLIC_URL)", err=True)
        raise typer.Exit(1)
    with _database(settings) as db, _explained():
        household_id = _pick("household", household, admin.household_choices(db))
        user_id = _pick_user(db, household_id, person)
        admin.set_server_admin(db, household_id, user_id, not remove)
        if remove:
            typer.echo(f"{person} is no longer an administrator of the server")
            return
        typer.echo(
            f"{person} is an administrator of the server now. Their passkeys were removed, because "
            "others could have one of them. They get a new one with this link, within 24 hours:"
        )
        typer.echo(invites.recover(db, settings, household_id, user_id, None))


@app.command()
def invite(
    household: Annotated[
        str | None,
        typer.Option(help="Name or id of the household to join. Without it, for a new one"),
    ] = None,
    recover: Annotated[
        str | None,
        typer.Option(help="Name or id of someone in the household who needs a new passkey"),
    ] = None,
) -> None:
    """Print a link that works once, to give to someone. Whoever has it can use it."""
    settings = Settings()
    if recover is not None and household is None:
        raise typer.BadParameter("--recover needs --household")
    with _database(settings) as db, _explained():
        if household is None:
            link = invites.invite_to_new_household(db, settings, None)
        else:
            household_id = _pick("household", household, admin.household_choices(db))
            if recover is None:
                link = invites.invite_to_join(db, settings, household_id, None)
            else:
                user_id = _pick_user(db, household_id, recover)
                link = invites.recover(db, settings, household_id, user_id, None)
    typer.echo(link)


@contextmanager
def _explained() -> Generator[None]:
    try:
        yield
    except TinkeeperError as error:
        typer.echo(error.message, err=True)
        raise typer.Exit(1) from None


def _pick_user(db: Connection, household_id: UUID, wanted: str) -> UUID:
    people = [(access.user.id, access.user.name) for access in admin.list_users(db, household_id)]
    return _pick("user", wanted, people)


def _pick(what: str, wanted: str, choices: list[tuple[UUID, str]]) -> UUID:
    found = [
        (choice, name)
        for choice, name in choices
        if wanted.casefold() in (name.casefold(), str(choice))
    ]
    if len(found) == 1:
        return found[0][0]
    typer.echo(f"There is {'more than one' if found else 'no'} {what} “{wanted}”:", err=True)
    for choice, name in found or choices:
        typer.echo(f"  {choice}  {name}", err=True)
    raise typer.Exit(1)


@app.command()
def dev_token() -> None:
    """Print an app session token. Needs the development login and the demo data."""
    settings = Settings()
    if not settings.dev_login:
        typer.echo("Set TINKEEPER_DEV_LOGIN=true to use this", err=True)
        raise typer.Exit(1)
    with _database(settings) as db, transaction(db):
        if db.execute(select(users.c.id).where(users.c.id == demo.USER_ID)).first() is None:
            typer.echo("Run `tinkeeper demo` first", err=True)
            raise typer.Exit(1)
        token, _ = auth.create_session(db, demo.USER_ID, "app", settings.app_session_lifetime)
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

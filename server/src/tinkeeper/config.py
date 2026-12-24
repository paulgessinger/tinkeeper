import re
from datetime import timedelta
from pathlib import Path
from typing import Annotated, Self
from urllib.parse import urlsplit

from pydantic import StringConstraints, field_validator, model_validator
from pydantic_settings import BaseSettings, SettingsConfigDict

type HttpsUrl = Annotated[str, StringConstraints(pattern=r"^https://\S+$")]


class Settings(BaseSettings):
    """Read from the environment, each name prefixed with ``TINKEEPER_``."""

    model_config = SettingsConfigDict(env_prefix="TINKEEPER_")

    data_dir: Path = Path("data")

    # Keep a local copy of Open Food Facts (about 2 GB) and update it every day.
    openfoodfacts_copy: bool = True
    # The program that fills it: a path, or a name to look for in PATH.
    openfoodfacts_importer: str = "tinkeeper-offimport"
    # Only for development: a folder that keeps the export itself (1.6 GB) and is kept up to date,
    # so that servers with an empty data folder or new tables do not download it again.
    openfoodfacts_downloads: Path | None = None

    # Where people reach this server, such as https://tinkeeper.example.org. Passkeys are bound
    # to its name and stop working if it changes.
    public_url: str | None = None

    dev_login: bool = False

    # Where people get the apps. Shown to those who have just joined.
    ios_app_url: HttpsUrl | None = None
    android_app_url: HttpsUrl | None = None

    web_session_lifetime: timedelta = timedelta(days=30)
    app_session_lifetime: timedelta = timedelta(days=365)

    @property
    def host(self) -> str | None:
        """The name that passkeys are bound to."""
        return urlsplit(self.public_url).hostname if self.public_url else None

    @property
    def database_path(self) -> Path:
        return self.data_dir / "tinkeeper.sqlite3"

    @property
    def openfoodfacts_path(self) -> Path:
        return self.data_dir / "openfoodfacts.sqlite3"

    @property
    def openfoodfacts_command(self) -> list[str]:
        """How to start the program that fills the copy."""
        command = [self.openfoodfacts_importer, str(self.openfoodfacts_path)]
        if self.openfoodfacts_downloads:
            command += ["--downloads", str(self.openfoodfacts_downloads)]
        return command

    @property
    def pictures_dir(self) -> Path:
        return self.data_dir / "pictures"

    @field_validator("openfoodfacts_downloads", mode="before")
    @classmethod
    def read_no_folder(cls, value: object) -> object:
        """compose.yaml sets it to nothing. As a path, that is the current folder."""
        return value or None

    @field_validator("public_url")
    @classmethod
    def check_public_url(cls, value: str | None) -> str | None:
        if value is None:
            return None
        parts = urlsplit(value.strip())
        host = parts.hostname or ""
        is_safe = parts.scheme == "https" or (parts.scheme, host) == ("http", "localhost")
        more = parts.path.strip("/") or parts.query or parts.fragment or "@" in parts.netloc
        if not is_safe or more:
            raise ValueError("The public address has to look like https://tinkeeper.example.org")
        # Browsers do not allow passkeys for an address without a name.
        if host != "localhost" and not re.fullmatch(r"([a-z0-9-]+\.)+[a-z][a-z0-9-]*", host):
            raise ValueError("The public address needs the name of a server, not a number")
        default = {"https": 443, "http": 80}[parts.scheme]
        port = "" if parts.port in (None, default) else f":{parts.port}"
        return f"{parts.scheme}://{host}{port}"

    @model_validator(mode="after")
    def check_login(self) -> Self:
        if self.dev_login and (self.public_url or "").startswith("https:"):
            raise ValueError("The development login lets anyone in and cannot be used in public")
        return self

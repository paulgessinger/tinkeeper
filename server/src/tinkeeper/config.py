from datetime import timedelta
from pathlib import Path
from typing import Self

from pydantic import model_validator
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    """Read from the environment, each name prefixed with ``TINKEEPER_``."""

    model_config = SettingsConfigDict(env_prefix="TINKEEPER_")

    data_dir: Path = Path("data")

    dev_login: bool = False
    oidc_issuer: str | None = None
    oidc_client_id: str | None = None
    oidc_client_secret: str | None = None
    # Names of the OIDC groups whose members are administrators, as a JSON list.
    # Empty means that nobody is one.
    oidc_admin_groups: frozenset[str] = frozenset()

    web_session_lifetime: timedelta = timedelta(hours=12)
    app_session_lifetime: timedelta = timedelta(days=365)

    @property
    def database_path(self) -> Path:
        return self.data_dir / "tinkeeper.sqlite3"

    @property
    def pictures_dir(self) -> Path:
        return self.data_dir / "pictures"

    @model_validator(mode="after")
    def check_login(self) -> Self:
        if self.dev_login and self.oidc_issuer:
            raise ValueError("The development login cannot be used together with OIDC")
        return self

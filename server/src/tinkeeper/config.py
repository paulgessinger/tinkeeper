from datetime import timedelta
from pathlib import Path
from typing import Self

from pydantic import SecretStr, model_validator
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    """Read from the environment, each name prefixed with ``TINKEEPER_``."""

    model_config = SettingsConfigDict(env_prefix="TINKEEPER_")

    data_dir: Path = Path("data")

    # Keep a local copy of Open Food Facts (about 2 GB) and update it every day.
    openfoodfacts_copy: bool = True

    dev_login: bool = False
    oidc_issuer: str | None = None
    # Shown on the button, as in "Sign in with Pocket ID".
    oidc_name: str = "Pocket ID"
    oidc_client_id: str | None = None
    oidc_client_secret: SecretStr | None = None
    # Names of the OIDC groups whose members are administrators, as a JSON list.
    # Empty means that nobody is one.
    oidc_admin_groups: frozenset[str] = frozenset()

    web_session_lifetime: timedelta = timedelta(hours=12)
    app_session_lifetime: timedelta = timedelta(days=365)

    @property
    def database_path(self) -> Path:
        return self.data_dir / "tinkeeper.sqlite3"

    @property
    def openfoodfacts_path(self) -> Path:
        return self.data_dir / "openfoodfacts.sqlite3"

    @property
    def pictures_dir(self) -> Path:
        return self.data_dir / "pictures"

    @model_validator(mode="after")
    def check_login(self) -> Self:
        oidc = (self.oidc_issuer, self.oidc_client_id, self.oidc_client_secret)
        # An empty value is a mistake too, such as an unset variable in a compose file.
        if self.dev_login and any(value is not None for value in oidc):
            raise ValueError("The development login cannot be used together with OIDC")
        if any(value is not None for value in oidc) and not all(
            value.get_secret_value() if isinstance(value, SecretStr) else value for value in oidc
        ):
            raise ValueError("OIDC needs an issuer, a client id and a client secret")
        return self

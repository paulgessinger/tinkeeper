from datetime import UTC, datetime


def now() -> datetime:
    """All stored times come from here: UTC and whole seconds, so that they sort as text."""
    return datetime.now(UTC).replace(microsecond=0)

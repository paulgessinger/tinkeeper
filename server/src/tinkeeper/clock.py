from datetime import UTC, datetime


def now() -> datetime:
    """All stored times come from here: UTC and whole seconds."""
    return datetime.now(UTC).replace(microsecond=0)

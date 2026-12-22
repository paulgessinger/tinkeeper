from datetime import UTC, date, datetime


def now() -> datetime:
    """All stored times come from here: UTC and whole seconds."""
    return datetime.now(UTC).replace(microsecond=0)


def local(time: datetime) -> datetime:
    """In the time zone of the server, set with ``TZ``. Where the client is, is not known."""
    return time.astimezone()


def today() -> date:
    return local(now()).date()

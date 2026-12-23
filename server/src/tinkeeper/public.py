"""What a server needs that anyone on the internet can reach."""

import ipaddress
import time
from collections.abc import Callable, MutableMapping
from threading import Lock
from typing import Annotated, Any, cast
from urllib.parse import urlsplit

from fastapi import Depends, HTTPException, Request, status
from starlette.datastructures import Headers, MutableHeaders
from starlette.responses import PlainTextResponse
from starlette.types import ASGIApp, Message, Receive, Scope, Send

from tinkeeper.config import Settings


class PublicAddress:
    """Refuses requests for other host names, and adds headers to every answer.

    During development the server is used at several addresses, so all of them are allowed.
    """

    def __init__(self, app: ASGIApp, settings: Settings) -> None:
        self.app = app
        address = urlsplit(settings.public_url or "")
        self._host = address.netloc if address.netloc and not settings.dev_login else None
        self._is_https = address.scheme == "https"
        # Browsers apply it to all ports of a host, so not if there may be other servers.
        self._only_https = self._is_https and address.port is None

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return

        async def send_with_headers(message: Message) -> None:
            if message["type"] == "http.response.start":
                headers = MutableHeaders(scope=message)
                headers["X-Content-Type-Options"] = "nosniff"
                # Not no-referrer: browsers would then send "Origin: null" with forms.
                headers["Referrer-Policy"] = "same-origin"
                if self._only_https:
                    headers["Strict-Transport-Security"] = "max-age=31536000"
            await send(message)

        # The check from inside the container uses another name.
        if self._is_allowed(scope) or scope["path"] == "/healthz":
            await self.app(scope, receive, send_with_headers)
        else:
            answer = PlainTextResponse("There is nothing at this address.", 421)
            await answer(scope, receive, send_with_headers)

    def _is_allowed(self, scope: MutableMapping[str, Any]) -> bool:
        if self._host is None:
            return True
        host = Headers(scope=scope).get("host", "").lower()
        # Some proxies add the usual port.
        return host.removesuffix(":443" if self._is_https else ":80") == self._host


ATTEMPTS = 30
ATTEMPTS_OF_A_SITE = 300
WINDOW = 60.0
MOST_ADDRESSES = 10_000


class Attempts:
    """Counts what somebody without a session can do that costs something.

    Tokens and passkeys cannot be guessed anyway, so this is only against overload. Everyone
    in a home has the same address, and so do many customers of a mobile network.
    """

    def __init__(self, clock: Callable[[], float] = time.monotonic) -> None:
        self._clock = clock
        self._lock = Lock()
        self._started = clock()
        self._counts: dict[str, int] = {}

    def is_allowed(self, address: str) -> bool:
        with self._lock:
            current = self._clock()
            if current - self._started >= WINDOW:
                self._started = current
                self._counts = {}
            return all(self._count(key, limit) for key, limit in networks(address))

    def _count(self, key: str, limit: int) -> bool:
        count = self._counts.get(key)
        if count is None and len(self._counts) >= MOST_ADDRESSES:
            # Not worth the memory. Refusing would let an attacker lock out everybody else.
            return True
        self._counts[key] = (count or 0) + 1
        return (count or 0) < limit


def networks(address: str) -> list[tuple[str, int]]:
    """With their limits, the largest one first. The last one is for a single customer.

    With IPv6 a customer has at least a /64 of addresses, and often up to a /48.
    """
    try:
        parsed = ipaddress.ip_address(address)
    except ValueError:
        return [(address, ATTEMPTS)]
    if isinstance(parsed, ipaddress.IPv6Address):
        if parsed.ipv4_mapped is None:
            limits = ((48, ATTEMPTS_OF_A_SITE), (64, ATTEMPTS))
            return [
                (str(ipaddress.ip_network((parsed, length), strict=False)), limit)
                for length, limit in limits
            ]
        parsed = parsed.ipv4_mapped
    return [(str(parsed), ATTEMPTS)]


def get_attempts(request: Request) -> Attempts:
    return cast(Attempts, request.app.state.attempts)


def _limited(request: Request, attempts: Annotated[Attempts, Depends(get_attempts)]) -> None:
    address = request.client.host if request.client else ""
    if not attempts.is_allowed(address):
        raise HTTPException(
            status.HTTP_429_TOO_MANY_REQUESTS,
            "Too many attempts. Please wait a minute.",
            {"Retry-After": str(int(WINDOW))},
        )


LIMITED = Depends(_limited)
"""For routes that work without a session."""

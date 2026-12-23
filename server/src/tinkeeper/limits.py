import asyncio
from contextlib import suppress

from starlette.exceptions import HTTPException
from starlette.types import ASGIApp, Message, Receive, Scope, Send

from tinkeeper.errors import ErrorCode
from tinkeeper.models import ErrorDetail, ErrorResponse
from tinkeeper.public import networks

UNFINISHED = 10


class _Refused(HTTPException):
    pass


class LimitBody:
    """Refuse large requests before they fill the memory, also without a Content-Length.

    The whole body is read and parsed before anything knows who sent it. Parsed JSON takes
    many times its size, so the limit has to be low. A body also has to arrive in time.

    Only so many bodies of one customer can be on their way at once. Otherwise a few bytes a
    minute would be enough to use up all requests that the server takes at the same time.
    """

    def __init__(self, app: ASGIApp, limit: int, seconds: float) -> None:
        self.app = app
        self.limit = limit
        self.seconds = seconds
        self._unfinished: dict[str, int] = {}

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        customer = networks(scope["client"][0] if scope.get("client") else "")[-1][0]
        # Without either of these headers there is no body.
        names = {name for name, _ in scope["headers"]}
        is_counted = not names.isdisjoint({b"content-length", b"transfer-encoding"})
        if is_counted:
            if self._unfinished.get(customer, 0) >= UNFINISHED:
                await _refuse(send, 429, "Too many requests at the same time")
                return
            self._unfinished[customer] = self._unfinished.get(customer, 0) + 1

        def arrived() -> None:
            nonlocal is_counted
            if is_counted:
                is_counted = False
                self._unfinished[customer] -= 1
                if not self._unfinished[customer]:
                    del self._unfinished[customer]

        size = 0
        is_complete = started = False
        refused: tuple[int, str] | None = None
        deadline = asyncio.get_running_loop().time() + self.seconds

        async def limited_receive() -> Message:
            nonlocal size, refused, is_complete
            if is_complete:
                return await receive()  # Waits for the end of the connection
            try:
                async with asyncio.timeout_at(deadline):
                    message = await receive()
            except TimeoutError:
                refused = 408, "The request took too long"
                raise _Refused(408) from None
            size += len(message.get("body", b""))
            if size > self.limit:
                refused = 413, "The request is too large"
                raise _Refused(413)
            is_complete = not message.get("more_body", False)
            if is_complete:
                arrived()
            return message

        async def replaced_send(message: Message) -> None:
            nonlocal started
            if refused and not started:
                return  # Answered below, whatever became of the error on its way
            started = True
            await send(message)

        try:
            with suppress(_Refused):
                await self.app(scope, limited_receive, replaced_send)
        finally:
            arrived()
        if refused and not started:
            await _refuse(send, *refused)


async def _refuse(send: Send, status: int, text: str) -> None:
    detail = ErrorDetail(code=ErrorCode.INVALID_REQUEST, message=text)
    body = ErrorResponse(error=detail).model_dump_json().encode()
    headers = [(b"content-type", b"application/json"), (b"connection", b"close")]
    await send({"type": "http.response.start", "status": status, "headers": headers})
    await send({"type": "http.response.body", "body": body})

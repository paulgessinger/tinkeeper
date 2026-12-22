import asyncio
from contextlib import suppress

from starlette.exceptions import HTTPException
from starlette.types import ASGIApp, Message, Receive, Scope, Send

from tinkeeper.errors import ErrorCode
from tinkeeper.models import ErrorDetail, ErrorResponse


class _Refused(HTTPException):
    pass


class LimitBody:
    """Refuse large requests before they fill the memory, also without a Content-Length.

    The whole body is read and parsed before anything knows who sent it. Parsed JSON takes
    many times its size, so the limit has to be low. A body also has to arrive in time.
    """

    def __init__(self, app: ASGIApp, limit: int, seconds: float) -> None:
        self.app = app
        self.limit = limit
        self.seconds = seconds

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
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
            return message

        async def replaced_send(message: Message) -> None:
            nonlocal started
            if refused and not started:
                return  # Answered below, whatever became of the error on its way
            started = True
            await send(message)

        with suppress(_Refused):
            await self.app(scope, limited_receive, replaced_send)
        if refused and not started:
            status, text = refused
            detail = ErrorDetail(code=ErrorCode.INVALID_REQUEST, message=text)
            body = ErrorResponse(error=detail).model_dump_json().encode()
            headers = [(b"content-type", b"application/json"), (b"connection", b"close")]
            await send({"type": "http.response.start", "status": status, "headers": headers})
            await send({"type": "http.response.body", "body": body})

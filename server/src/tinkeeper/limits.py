from contextlib import suppress

from starlette.exceptions import HTTPException
from starlette.types import ASGIApp, Message, Receive, Scope, Send

from tinkeeper.errors import ErrorCode
from tinkeeper.models import ErrorDetail, ErrorResponse


class _TooLarge(HTTPException):
    def __init__(self) -> None:
        super().__init__(413)


class LimitBody:
    """Refuse large requests before they fill the memory, also without a Content-Length."""

    def __init__(self, app: ASGIApp, limit: int) -> None:
        self.app = app
        self.limit = limit

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        size = 0
        refused = started = False

        async def limited_receive() -> Message:
            nonlocal size, refused
            message = await receive()
            size += len(message.get("body", b""))
            if size > self.limit:
                refused = True
                raise _TooLarge
            return message

        async def replaced_send(message: Message) -> None:
            nonlocal started
            if refused and not started:
                return  # Answered below, whatever became of the error on its way
            started = True
            await send(message)

        with suppress(_TooLarge):
            await self.app(scope, limited_receive, replaced_send)
        if refused and not started:
            detail = ErrorDetail(code=ErrorCode.INVALID_REQUEST, message="The request is too large")
            body = ErrorResponse(error=detail).model_dump_json().encode()
            headers = [(b"content-type", b"application/json"), (b"connection", b"close")]
            await send({"type": "http.response.start", "status": 413, "headers": headers})
            await send({"type": "http.response.body", "body": body})

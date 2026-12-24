from enum import StrEnum


class ErrorCode(StrEnum):
    """Codes the app can react to. The message is for people and may change."""

    INVALID_REQUEST = "invalid_request"
    INVALID_BARCODE = "invalid_barcode"
    NOT_SIGNED_IN = "not_signed_in"
    NOT_ADMIN = "not_admin"
    NOT_FOUND = "not_found"
    ID_REUSED = "id_reused"
    NOT_ENOUGH_STOCK = "not_enough_stock"
    STILL_IN_STOCK = "still_in_stock"
    PRODUCTS_CHANGED = "products_changed"
    ALREADY_UNDONE = "already_undone"
    CANNOT_UNDO = "cannot_undo"
    NAME_TAKEN = "name_taken"
    LAST_LOCATION = "last_location"
    BARCODE_TAKEN = "barcode_taken"
    ALREADY_RESOLVED = "already_resolved"
    LINE_DONE = "line_done"
    LOGIN_FAILED = "login_failed"
    INTERNAL = "internal"


STATUS: dict[ErrorCode, int] = {
    ErrorCode.INVALID_REQUEST: 422,
    ErrorCode.INVALID_BARCODE: 422,
    ErrorCode.NOT_SIGNED_IN: 401,
    ErrorCode.NOT_ADMIN: 403,
    ErrorCode.NOT_FOUND: 404,
    ErrorCode.LOGIN_FAILED: 400,
    ErrorCode.INTERNAL: 500,
}


class TinkeeperError(Exception):
    """Reported to the client as an ``ErrorResponse``. Conflicts (409) are the default."""

    def __init__(self, code: ErrorCode, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message

    @property
    def status(self) -> int:
        return STATUS.get(self.code, 409)


class LocationInUse(Exception):
    """The message is for people. There is no error code, because only the web gets this: a
    location that a phone deletes stays if somebody has used it meanwhile."""

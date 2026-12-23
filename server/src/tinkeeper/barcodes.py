from tinkeeper.errors import ErrorCode, TinkeeperError


def normalise(code: str) -> str:
    """Return the form barcodes are stored in: 8, 13 or 14 digits with a valid check digit.

    A UPC-A code is an EAN-13 code without its leading zero. Clients have to expand UPC-E.
    """
    if not (code.isascii() and code.isdigit() and len(code) in (8, 12, 13, 14)):
        raise TinkeeperError(ErrorCode.INVALID_BARCODE, "This is not a product barcode")
    digits = [int(c) for c in reversed(code)]
    if (sum(digits[::2]) + 3 * sum(digits[1::2])) % 10:
        raise TinkeeperError(ErrorCode.INVALID_BARCODE, "The barcode was not read correctly")
    if len(code) == 14 and code[0] == "0":
        code = code[1:]
    return code.zfill(13) if len(code) == 12 else code


def is_shop_internal(code: str) -> bool:
    """Whether a normalised code is from a range that shops use for themselves.

    Eight digits starting with 2 are such a range too, but Lidl, Aldi, Penny and others print them
    on their own brands, always the same for a product. They have no room for a price or weight.
    """
    if len(code) == 8:
        return code[0] == "0"
    return len(code) == 13 and (code[0] == "2" or code[:2] in ("02", "04"))

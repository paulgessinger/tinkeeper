import pytest

from tinkeeper.barcodes import is_shop_internal, normalise
from tinkeeper.errors import ErrorCode, TinkeeperError


@pytest.mark.parametrize(
    ("scanned", "stored"),
    [
        ("3017620422003", "3017620422003"),
        ("036000291452", "0036000291452"),
        ("0036000291452", "0036000291452"),
        ("03017620422003", "3017620422003"),
        ("96385074", "96385074"),
    ],
)
def test_normalise(scanned: str, stored: str) -> None:
    assert normalise(scanned) == stored


@pytest.mark.parametrize("scanned", ["", "3017620422004", "123", "30176204220o3", "٣٠١٧٦٢٠٤"])
def test_rejects_what_is_not_a_barcode(scanned: str) -> None:
    with pytest.raises(TinkeeperError) as error:
        normalise(scanned)
    assert error.value.code == ErrorCode.INVALID_BARCODE


@pytest.mark.parametrize(
    ("code", "internal"),
    [
        ("2012345678900", True),
        ("0212345678909", True),
        ("3017620422003", False),
        ("01234565", True),
        # A wafer from Lidl
        ("20238902", False),
    ],
)
def test_shop_internal(code: str, internal: bool) -> None:
    assert is_shop_internal(code) is internal

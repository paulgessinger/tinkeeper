"""Open Food Facts: asking its API, and converting its records to ``ProductInfo``."""

from typing import Any

from tinkeeper.models import ProductInfo

SOURCE = "openfoodfacts"


def to_product_info(code: str, payload: dict[str, Any]) -> ProductInfo:
    raise NotImplementedError

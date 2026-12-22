from uuid import uuid4

import pytest
from sqlalchemy import Connection

from tinkeeper.demo import demo_id
from tinkeeper.errors import TinkeeperError
from tinkeeper.models import ProductInfo, Size, SizeUnit
from tinkeeper.products import get_products, merge


def test_merge() -> None:
    size = Size(value=400, unit=SizeUnit.GRAM)
    merged = merge(
        {"name": "Mine", "brand": None},
        [ProductInfo(name="Theirs", brand="Wrong"), ProductInfo(name="Last", size=size)],
    )
    assert merged == ProductInfo(name="Mine", brand=None, size=size)


def test_get_products(db: Connection) -> None:
    ids = [demo_id("Rauch Apple juice"), demo_id("Mutti Peeled tomatoes")]
    juice, tomatoes = get_products(db, ids)
    assert (juice.display_name, juice.count) == ("Apple juice", 6)
    assert tomatoes.parent.name == "Canned tomatoes"
    assert [lot.count for lot in tomatoes.lots] == [1, 3]
    assert tomatoes.info.brand == "Mutti"


def test_unknown_product(db: Connection) -> None:
    with pytest.raises(TinkeeperError):
        get_products(db, [uuid4()])

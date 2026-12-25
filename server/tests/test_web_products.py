"""Editing, merging and deleting products and parent products on the web pages."""

import re
from collections.abc import Generator
from html import unescape
from uuid import UUID, uuid4

import httpx2
import pytest
from conftest import scripts
from fastapi import FastAPI
from fastapi.testclient import TestClient
from sqlalchemy import Connection, func, insert, select, update
from test_lookup import NUTELLA as RECORDED_CODE
from test_lookup import Upstream
from test_web import text

from tinkeeper import openfoodfacts, products, schema, stock
from tinkeeper.clock import now
from tinkeeper.db import transaction
from tinkeeper.demo import CELLAR, HOUSEHOLD_ID, PANTRY, demo_id
from tinkeeper.models import (
    Barcode,
    Minimum,
    MinimumUnit,
    PackageLook,
    PackageShape,
    ParentCreate,
    Product,
    ProductCreate,
    ProductField,
    ProductInfo,
    ProductUpdate,
    Size,
    SizeUnit,
)

SAME_SITE = {"Origin": "http://testserver"}
TOMATOES, OIL, EGGS = demo_id("Canned tomatoes"), demo_id("Olive oil"), demo_id("Eggs")
MUTTI, CIRIO = demo_id("Mutti Peeled tomatoes"), demo_id("Cirio Chopped tomatoes")
CODE, OTHER_CODE = "96385074", "4006381333931"
MUTTI_CODE = "4000000000044"

SPREAD = UUID("00000000-0000-4000-8000-000000000001")
# In the order in which they are shown, if they are made at the same moment.
NUTELLA, ORGANIC = (UUID(f"00000000-0000-4000-8000-00000000000{n}") for n in (2, 3))


@pytest.fixture
def browser(app: FastAPI, db: Connection) -> Generator[TestClient]:
    """Signed in as a regular user."""
    with TestClient(app, headers=SAME_SITE, follow_redirects=False) as client:
        client.post("/login", data={"name": "Ada", "household": "Demo"})
        yield client


@pytest.fixture(autouse=True)
def upstream(monkeypatch: pytest.MonkeyPatch) -> Upstream:
    upstream = Upstream()
    client = openfoodfacts.Client(httpx2.MockTransport(upstream))
    monkeypatch.setattr(openfoodfacts, "client", client)
    return upstream


@pytest.fixture
def spread(db: Connection) -> None:
    """A parent product with two products, and nothing at home."""
    with transaction(db):
        db.execute(
            insert(schema.source_records).values(
                source="openfoodfacts",
                code=CODE,
                payload={"code": CODE, "product_name": "Nutella 400", "quantity": "400 g"},
                fetched_at=now(),
            )
        )
    parent = ParentCreate(id=SPREAD, name="Hazelnut spread", default_location_id=CELLAR)
    stock.create_parent(db, HOUSEHOLD_ID, parent)
    size = Size(value=450, unit=SizeUnit.GRAM)
    for product_id, code, info in (
        (NUTELLA, Barcode(code=CODE), ProductInfo(name="Nutella", brand="Ferrero", size=size)),
        (ORGANIC, None, ProductInfo(brand="Rapunzel")),
    ):
        new = ProductCreate(id=product_id, parent_id=SPREAD, barcode=code, edits=info)
        products.create_product(db, HOUSEHOLD_ID, new)
    db.rollback()


def product_of(db: Connection, product_id: UUID) -> Product:
    db.rollback()
    return products.get_products(db, HOUSEHOLD_ID, [product_id])[0]


def send_twice(browser: TestClient, path: str, form: dict[str, list[str]]) -> str:
    """As with a double click. Returns where the second one leads, which the browser shows."""
    assert browser.post(path, data=form).status_code == 303
    again = browser.post(path, data=form)
    assert again.status_code == 303
    return again.headers["location"]


def exists(db: Connection, *ids: UUID) -> list[bool]:
    db.rollback()
    everything = stock.list_products(db, HOUSEHOLD_ID).parents
    there = {entry.parent.id for entry in everything}
    there |= {product.id for entry in everything for product in entry.products}
    return [i in there for i in ids]


def fields(html: str) -> dict[str, list[str]]:
    """The hidden fields of a page."""
    result: dict[str, list[str]] = {}
    for name, value in re.findall(r'<input type="hidden" name="(\w+)" value="([^"]*)"', html):
        result.setdefault(name, []).append(value)
    return result


def product_form(product_id: UUID, browser: TestClient, **values: str) -> dict[str, str]:
    """The form as the browser would send it, with some fields changed."""
    html = browser.get(f"/products/{product_id}/edit").text
    chosen = re.findall(r'<option value="([^"]+)" selected', html)
    shape = re.findall(r'name="shape" value="(\w*)" checked', html)
    form = {
        "new_parent_id": fields(html)["new_parent_id"][0],
        "parent": chosen[0],
        "seen": unescape(fields(html)["seen"][0]),
        "seen_parent": fields(html)["seen_parent"][0],
        "size_unit": chosen[1] if len(chosen) > 1 else "g",
        "shape": shape[0],
    }
    if look := re.findall(r'name="look" value="([^"]*)" checked', html):
        form["look"] = look[0]
    for name in ("name", "brand", "size"):
        form[name] = re.findall(rf'id="{name}" name="{name}" value="([^"]*)"', html)[0]
    return form | values


# Safety


@pytest.mark.usefixtures("spread")
def test_forms_are_safe(app: FastAPI, browser: TestClient, db: Connection) -> None:
    paths = [
        "/products/delete",
        "/products/delete/confirmed",
        *(f"/parents/{SPREAD}/{action}" for action in ("edit", "merge", "delete")),
        *(f"/products/{NUTELLA}/{action}" for action in ("edit", "barcodes", "delete")),
    ]
    form = {
        "parent": str(SPREAD),
        "product_count": "2",
        "into": str(EGGS),
        "parent_name": "Mine",
        "default_location_id": str(PANTRY),
        "name": "Mine",
        "code": OTHER_CODE,
        "items_per_scan": "1",
    }
    before = stock.list_products(db, HOUSEHOLD_ID)
    db.rollback()
    with TestClient(app, headers=SAME_SITE, follow_redirects=False) as stranger:
        for path in paths:
            assert stranger.post(path, data=form).headers["location"] == "/login"
            for headers in ({"Origin": "https://evil.example"}, {"Sec-Fetch-Site": "cross-site"}):
                assert browser.post(path, data=form, headers=headers).status_code == 403
    assert stock.list_products(db, HOUSEHOLD_ID) == before


@pytest.mark.usefixtures("spread")
def test_pages_escape_names_and_keep_the_policy(browser: TestClient, db: Connection) -> None:
    name = "<script>alert('\"&"
    with transaction(db):
        db.execute(update(schema.parents).values(name=name))
        db.execute(
            update(schema.product_edits)
            .where(schema.product_edits.c.field == "name")
            .values(value=name)
        )
    selected = {"parent": str(SPREAD), "product": str(NUTELLA)}
    pages = [
        browser.get(path)
        for path in (
            "/products",
            "/products?unused=true&all=true",
            f"/parents/{SPREAD}/edit",
            f"/parents/{SPREAD}/merge",
            f"/parents/{SPREAD}/merge?into={EGGS}",
            f"/parents/{SPREAD}/delete",
            f"/parents/{EGGS}/delete",
            f"/products/{NUTELLA}/edit",
            f"/products/{NUTELLA}/delete",
            f"/products/{MUTTI}/delete",
        )
    ]
    pages.append(browser.post("/products/delete", data=selected))
    pages.append(browser.get("/products", params={"q": name}))
    for page in pages:
        assert page.status_code == 200
        assert scripts(page.text) == ["app.js"] and "&lt;script&gt;" in page.text
        assert " style=" not in page.text
        assert "unsafe" not in page.headers["content-security-policy"]


# All products


@pytest.mark.usefixtures("spread")
def test_table(browser: TestClient) -> None:
    html = browser.get("/products").text
    page = text(html)
    assert "Peeled tomatoes Mutti 400 g 4 4000000000044 Edit Peeled tomatoes" in page
    assert "Hazelnut spread 0 Cellar" in page
    assert "Nutella Ferrero 450 g 0 96385074" in page
    assert "Unused 1" in page
    for path in (f"/parents/{SPREAD}/edit", f"/products/{NUTELLA}/edit", f"/parents/{SPREAD}"):
        assert f'href="{path}"' in html
    # What is at home cannot be selected.
    assert re.search(rf'value="{TOMATOES}"[^>]* disabled', html)
    assert re.search(rf'value="{NUTELLA}" aria-label="Select Nutella">', html)

    unused = browser.get("/products?unused=true").text
    assert str(SPREAD) in unused and str(TOMATOES) not in unused


@pytest.mark.usefixtures("spread")
def test_search(browser: TestClient) -> None:
    html = browser.get("/products?q=ferrero").text
    assert "1 found for “ferrero”" in text(html)
    assert str(NUTELLA) in html and str(MUTTI) not in html
    assert 'href="/products?q=ferrero&amp;unused=true"' in html
    html = browser.get("/products?q=mutti&unused=true").text
    assert "No unused product has this in its name." in html
    assert "No product has this" in browser.get("/products?q=nothing").text


@pytest.mark.usefixtures("spread")
def test_select_all_covers_what_is_shown(browser: TestClient, db: Connection) -> None:
    with transaction(db):
        db.execute(update(schema.lots).where(schema.lots.c.product_id == CIRIO).values(count=0))

    def checked(path: str) -> set[str]:
        return set(re.findall(r'value="([^"]*)"[^>]* checked', browser.get(path).text))

    assert checked("/products") == set()
    # The products of a selected parent product are included, without being selected themselves.
    assert checked("/products?all=true") == {str(SPREAD), str(CIRIO)}
    assert checked("/products?all=true&q=nutella") == {str(SPREAD)}
    assert checked("/products?all=true&unused=true") == {str(SPREAD)}


@pytest.mark.usefixtures("spread")
def test_delete_several(browser: TestClient, db: Connection) -> None:
    with transaction(db):
        db.execute(update(schema.lots).where(schema.lots.c.product_id == CIRIO).values(count=0))
    selected = {"parent": [str(SPREAD)], "product": [str(CIRIO), str(NUTELLA)], "unused": "true"}
    asked = browser.post("/products/delete", data=selected)
    page = text(asked.text)
    assert "Delete 2 entries?" in page
    assert "Hazelnut spread with Ferrero Nutella 450 g, Rapunzel Hazelnut spread" in page
    assert "Cirio Chopped tomatoes 400 g Part of Canned tomatoes, which stays" in page
    assert exists(db, SPREAD, NUTELLA, CIRIO) == [True] * 3

    form = fields(asked.text)
    assert form["product_count"] == ["2"] and form["product"] == [str(CIRIO)]
    after = send_twice(browser, "/products/delete/confirmed", form)
    assert after == "/products?unused=true&done=products-deleted"
    assert "What was selected was deleted." in browser.get(after).text
    assert exists(db, SPREAD, NUTELLA, ORGANIC, CIRIO) == [False] * 4
    assert exists(db, TOMATOES, MUTTI) == [True] * 2


@pytest.mark.usefixtures("spread")
def test_what_cannot_be_deleted_stays(browser: TestClient, db: Connection) -> None:
    # Something was put in while the table was open.
    selected = {"parent": [str(SPREAD), str(OIL)], "product": [str(MUTTI)]}
    asked = browser.post("/products/delete", data=selected).text
    assert "Delete 1 entry?" in asked
    assert "Olive oil : 1 at home" in text(asked) and "0 at home" not in text(asked)
    assert "Mutti Peeled tomatoes : 4 at home" in text(asked)
    assert fields(asked)["parent"] == [str(SPREAD)] and "product" not in fields(asked)

    only = browser.post("/products/delete", data={"parent": str(OIL)}).text
    assert "This cannot be deleted yet" in only and "<button>Delete</button>" not in only

    # And here while the question was open: another product, and something put in.
    third = ProductCreate(id=uuid4(), parent_id=SPREAD, edits=ProductInfo(name="Third"))
    products.create_product(db, HOUSEHOLD_ID, third)
    single = ProductCreate(id=uuid4(), parent_id=EGGS)
    products.create_product(db, HOUSEHOLD_ID, single)
    form = {
        "parent": [str(SPREAD), str(OIL)],
        "product_count": ["2", "1"],
        "product": [str(single.id), str(MUTTI)],
    }
    answer = browser.post("/products/delete/confirmed", data=form)
    assert answer.status_code == 409
    page = text(answer.text)
    assert "Not everything was deleted" in page
    assert "Hazelnut spread : It has other products by now." in page
    assert "Olive oil : There is still something of it at home." in page
    assert "Mutti Peeled tomatoes : There is still something of it at home." in page
    # Still selected, so that it can be tried again.
    assert re.search(rf'value="{SPREAD}"[^>]* checked', answer.text)
    assert exists(db, SPREAD, NUTELLA, OIL, MUTTI) == [True] * 4
    assert exists(db, single.id) == [False]


def test_too_many_at_once(browser: TestClient) -> None:
    answer = browser.post("/products/delete", data={"product": [str(uuid4())] * 2001})
    assert answer.status_code == 422 and "Select up to 2000 at once." in answer.text
    answer = browser.post("/products/delete", data={"product": [str(uuid4())] * 3000})
    assert answer.status_code == 413 and "The request is too large." in answer.text


def test_large_selections(browser: TestClient, db: Connection) -> None:
    """Both forms are larger than other requests may be, and have more fields."""
    longest = {
        "q": "ü" * 200,
        "parent": [str(uuid4()) for _ in range(2000)],
        "product_count": ["999"] * 2000,
    }
    for path in ("/products/delete", "/products/delete/confirmed"):
        answer = browser.post(path, data=longest)
        assert answer.status_code == 404 and "exist" in answer.text

    ids = [uuid4() for _ in range(600)]
    row = {"household_id": HOUSEHOLD_ID, "default_location_id": CELLAR, "asks_for_expiry": True}
    with transaction(db):
        db.execute(
            insert(schema.parents),
            [row | {"id": i, "name": f"P {i}", "name_key": f"p {i}"} for i in ids],
        )
    asked = browser.post("/products/delete", data={"parent": [str(i) for i in ids]})
    assert "Delete 600 entries?" in asked.text
    assert browser.post("/products/delete/confirmed", data=fields(asked.text)).status_code == 303
    assert not any(exists(db, *ids))


@pytest.mark.usefixtures("spread")
def test_selection_that_is_gone(browser: TestClient, db: Connection) -> None:
    nothing = browser.post("/products/delete", data={"q": "nutella"})
    assert nothing.status_code == 422
    assert "Select what to delete first." in nothing.text and 'value="nutella"' in nothing.text
    unknown = {"parent": [str(uuid4()), str(SPREAD)], "product_count": ["1", "2"]}
    assert browser.post("/products/delete", data=unknown).status_code == 404
    incomplete = browser.post("/products/delete/confirmed", data={"parent": str(SPREAD)})
    assert incomplete.status_code == 422
    assert exists(db, SPREAD) == [True]
    # Merged in the meantime, for example. The others are deleted and the page says so.
    answer = browser.post("/products/delete/confirmed", data=unknown)
    assert answer.status_code == 409
    assert "One of them : It does not exist any more." in text(answer.text)
    assert exists(db, SPREAD) == [False]


# Parent products


def test_edit_parent(browser: TestClient, db: Connection) -> None:
    path = f"/parents/{TOMATOES}/edit"
    html = browser.get(path).text
    assert 'name="parent_name" value="Canned tomatoes"' in html
    assert 'name="minimum" value="4"' in html
    assert "apply to everything put in from now on" in html
    form = {
        "parent_name": "Tinned tomatoes",
        "default_location_id": str(CELLAR),
        "minimum": "1.5",
        "minimum_unit": "kg",
        "asks_for_weight": "true",
    }
    changed = browser.post(path, data=form)
    assert changed.headers["location"] == f"/parents/{TOMATOES}?done=parent-changed"
    assert "The parent product was changed." in browser.get(changed.headers["location"]).text
    parent = stock.get_parent(db, HOUSEHOLD_ID, TOMATOES).parent
    assert (parent.name, parent.default_location_id) == ("Tinned tomatoes", CELLAR)
    assert parent.minimum == Minimum(value=1500, unit=MinimumUnit.GRAM)
    assert (parent.asks_for_expiry, parent.asks_for_weight) == (False, True)


@pytest.mark.parametrize(
    ("wrong", "status", "message"),
    [
        ({"parent_name": " "}, 422, "Enter a name"),
        ({"parent_name": "olive OIL"}, 409, "exists already"),
        ({"minimum": "1.5"}, 422, "The minimum has to be a number"),
        ({"default_location_id": ""}, 422, "Choose where it is usually kept."),
    ],
)
def test_mistakes_in_a_parent(
    browser: TestClient, db: Connection, wrong: dict[str, str], status: int, message: str
) -> None:
    before = stock.get_parent(db, HOUSEHOLD_ID, TOMATOES)
    db.rollback()
    form = {"parent_name": "Mine", "default_location_id": str(CELLAR), "minimum": "7"} | wrong
    answer = browser.post(f"/parents/{TOMATOES}/edit", data=form)
    assert answer.status_code == status
    assert message in answer.text
    assert f'name="parent_name" value="{form["parent_name"]}"' in answer.text
    assert f'name="minimum" value="{form["minimum"]}"' in answer.text
    assert stock.get_parent(db, HOUSEHOLD_ID, TOMATOES) == before


@pytest.mark.usefixtures("spread")
def test_merge(browser: TestClient, db: Connection) -> None:
    path = f"/parents/{TOMATOES}/merge"
    choose = browser.get(path).text
    assert f'<option value="{SPREAD}">' in choose and f'<option value="{TOMATOES}">' not in choose
    asked = text(browser.get(f"{path}?into={SPREAD}").text)
    assert "Merge into “Hazelnut spread”?" in asked
    assert "Mutti Peeled tomatoes 400 g" in asked and "Cirio Chopped tomatoes 400 g" in asked
    assert "keeps its settings and takes over the minimum of 4." in asked
    kept = text(browser.get(f"{path}?into={OIL}").text)
    assert "keeps its settings, also its minimum of 2." in kept
    assert exists(db, TOMATOES) == [True]

    after = send_twice(browser, path, {"into": [str(SPREAD)]})
    assert after == f"/parents/{SPREAD}?done=parents-merged"
    assert "The parent products were merged." in browser.get(after).text
    assert exists(db, TOMATOES) == [False]
    parent = stock.get_parent(db, HOUSEHOLD_ID, SPREAD).parent
    assert (parent.product_count, parent.count) == (4, 7)
    assert parent.minimum == Minimum(value=4, unit=MinimumUnit.ITEMS)


@pytest.mark.usefixtures("spread")
def test_merge_mistakes(browser: TestClient, db: Connection) -> None:
    path = f"/parents/{SPREAD}/merge"
    assert "What has no name of its own is called" in browser.get(f"{path}?into={OIL}").text
    for into in ("", "x"):
        answer = browser.get(path, params={"into": into})
        assert answer.status_code == 422 and "Choose a parent product." in answer.text
        assert browser.post(path, data={"into": into}).status_code == 422
    assert browser.get(f"{path}?into={SPREAD}").status_code == 422
    assert "These are the same" in browser.post(path, data={"into": str(SPREAD)}).text
    assert exists(db, SPREAD) == [True]


@pytest.mark.usefixtures("spread")
def test_delete_parent(browser: TestClient, db: Connection) -> None:
    refused = browser.get(f"/parents/{OIL}/delete").text
    assert "1 item is still at home. Take it out first." in refused
    assert "<form" not in refused.split("<main")[1]
    answer = browser.post(f"/parents/{OIL}/delete", data={"product_count": "1"})
    assert answer.status_code == 409 and "still at home" in answer.text

    path = f"/parents/{SPREAD}/delete"
    html = browser.get(path).text
    assert "This also deletes its 2 products: Ferrero Nutella 450 g" in text(html)
    third = ProductCreate(id=uuid4(), parent_id=SPREAD, edits=ProductInfo(name="Third"))
    products.create_product(db, HOUSEHOLD_ID, third)
    answer = browser.post(path, data=fields(html))
    assert answer.status_code == 409
    assert "It has other products by now." in answer.text and "Third" in answer.text
    assert send_twice(browser, path, fields(answer.text)) == "/products?done=parent-deleted"
    assert exists(db, SPREAD, NUTELLA, OIL) == [False, False, True]


# Products


@pytest.mark.usefixtures("spread")
def test_edit_product(browser: TestClient, db: Connection) -> None:
    path = f"/products/{NUTELLA}/edit"
    html = browser.get(path).text
    assert "Open Food Facts says “Nutella 400”." in html
    assert "Open Food Facts says “400 g”." in html
    assert "Without a name it is shown as “Hazelnut spread”." in html
    # Nothing changed, so everything keeps following its source.
    before = product_of(db, NUTELLA)
    assert browser.post(path, data=product_form(NUTELLA, browser)).status_code == 303
    assert product_of(db, NUTELLA) == before

    form = product_form(NUTELLA, browser, name="Nutella 400", brand="", size="1.2", shape="jar")
    form["size_unit"] = "kg"
    changed = browser.post(path, data=form)
    assert changed.headers["location"] == f"/parents/{SPREAD}?done=product-changed"
    product = product_of(db, NUTELLA)
    assert product.info.brand is None and product.info.shape == PackageShape.JAR
    assert product.info.size == Size(value=1200, unit=SizeUnit.GRAM)
    assert ProductField.NAME not in product.edited_fields

    wrong = browser.post(path, data=form | {"size": "much", "name": "Typed"})
    assert wrong.status_code == 422
    assert "The size has to be a number" in wrong.text
    assert 'value="much"' in wrong.text and 'value="Typed"' in wrong.text
    assert product_of(db, NUTELLA) == product


def test_color_of_a_product(browser: TestClient, db: Connection) -> None:
    path = f"/products/{MUTTI}/edit"

    def save(**values: str) -> Product:
        form = product_form(MUTTI, browser, **values)
        assert browser.post(path, data=form).status_code == 303
        return product_of(db, MUTTI)

    assert product_form(MUTTI, browser)["shape"] == "tin"
    assert product_form(MUTTI, browser)["look"] == "auto"
    navy = PackageLook(drawing="tin", palette="navy")
    assert save(look="tin/navy").info.look == navy
    # It is shown as chosen, stays if something else changes, and is drawn everywhere.
    assert product_form(MUTTI, browser)["look"] == "tin/navy"
    summary = browser.get(path).text.partition("<summary>")[2].partition("</summary>")[0]
    assert 'class="package navy"' in summary
    assert save(name="Whole").info.look == navy
    db.rollback()
    parent = stock.get_parent(db, HOUSEHOLD_ID, TOMATOES).parent
    assert navy in [package.look for package in parent.packages]
    for page in (f"/parents/{TOMATOES}", "/put-in?q=whole"):
        assert 'class="package navy"' in browser.get(page).text, page

    # A form that is shown again keeps what was chosen.
    form = product_form(MUTTI, browser, look="tin/plum", size="much")
    assert 'value="tin/plum" checked' in browser.post(path, data=form).text

    # The colour of the old shape is still sent, although it is not shown any more.
    product = save(shape="jar")
    assert (product.info.shape, product.info.look) == (PackageShape.JAR, None)
    assert ProductField.LOOK not in product.edited_fields
    assert save(shape="tin").info.look is None

    assert save(shape="box", look="flat-box/ice").info.look == PackageLook(
        drawing="flat-box", palette="ice"
    )
    product = save(look="auto")
    assert product.info.look is None and ProductField.LOOK not in product.edited_fields
    assert save(look="tin/nothing").info.look is None


def test_color_without_a_shape(browser: TestClient, db: Connection) -> None:
    """There are none to choose from, so the form says nothing about it."""
    kraft = PackageLook(drawing="other", palette="kraft")
    products.update_product(
        db,
        HOUSEHOLD_ID,
        MUTTI,
        ProductUpdate(edits=ProductInfo(look=kraft), clear=[ProductField.SHAPE]),
    )
    form = product_form(MUTTI, browser, name="Whole")
    assert form["shape"] == "" and "look" not in form
    assert browser.post(f"/products/{MUTTI}/edit", data=form).status_code == 303
    assert product_of(db, MUTTI).info.look == kraft


@pytest.mark.usefixtures("spread")
def test_changes_of_two_people(browser: TestClient, db: Connection) -> None:
    """A form that was open meanwhile only changes what was changed in it."""
    path = f"/products/{MUTTI}/edit"
    first, second = (product_form(MUTTI, browser) for _ in range(2))
    other = {"name": "By B", "size": "800", "parent": str(SPREAD)}
    assert browser.post(path, data=second | other).status_code == 303
    assert browser.post(path, data=first | {"brand": "By A"}).status_code == 303
    product = product_of(db, MUTTI)
    assert (product.info.name, product.info.brand) == ("By B", "By A")
    assert product.info.size and product.info.size.value == 800
    assert product.parent.id == SPREAD

    path = f"/parents/{TOMATOES}/edit"
    seen = unescape(fields(browser.get(path).text)["seen"][0])
    form = {"parent_name": "Canned tomatoes", "default_location_id": str(PANTRY)}
    form |= {"minimum": "4", "minimum_unit": "items", "asks_for_expiry": "true", "seen": seen}
    assert browser.post(path, data=form | {"minimum": "9"}).status_code == 303
    assert browser.post(path, data=form | {"asks_for_weight": "true"}).status_code == 303
    db.rollback()
    parent = stock.get_parent(db, HOUSEHOLD_ID, TOMATOES).parent
    assert parent.minimum and parent.minimum.value == 9
    assert parent.asks_for_weight

    broken = browser.post(path, data=form | {"seen": "x"})
    assert broken.status_code == 422 and "not complete" in broken.text


@pytest.mark.usefixtures("spread")
def test_open_form_keeps_following_the_source(browser: TestClient, db: Connection) -> None:
    products.update_product(
        db, HOUSEHOLD_ID, NUTELLA, ProductUpdate(reset=[ProductField.NAME, ProductField.SIZE])
    )
    form = product_form(NUTELLA, browser, brand="Mine")
    payload = {"code": CODE, "product_name": "Nutella new", "quantity": "450 g"}
    with transaction(db):
        db.execute(update(schema.source_records).values(payload=payload))
    browser.post(f"/products/{NUTELLA}/edit", data=form)
    product = product_of(db, NUTELLA)
    assert (product.info.name, product.info.brand) == ("Nutella new", "Mine")
    assert product.edited_fields == [ProductField.BRAND]


@pytest.mark.usefixtures("spread")
def test_move_product(browser: TestClient, db: Connection) -> None:
    form = product_form(MUTTI, browser, parent=str(SPREAD))
    moved = browser.post(f"/products/{MUTTI}/edit", data=form)
    assert moved.headers["location"] == f"/parents/{SPREAD}?done=product-changed"
    assert product_of(db, MUTTI).parent.id == SPREAD and product_of(db, MUTTI).count == 4

    unknown = browser.post(f"/products/{MUTTI}/edit", data=form | {"parent": str(uuid4())})
    assert unknown.status_code == 404
    nowhere = browser.post(f"/products/{MUTTI}/edit", data=form | {"parent": ""})
    assert nowhere.status_code == 422 and "Choose a parent product." in nowhere.text


def test_move_to_a_new_parent(browser: TestClient, db: Connection) -> None:
    path = f"/products/{MUTTI}/edit"
    count = select(func.count()).select_from(schema.parents)
    count = count.where(schema.parents.c.household_id == HOUSEHOLD_ID)
    before = db.execute(count).scalar_one()
    form = product_form(MUTTI, browser, parent="new", new_parent_name="Peeled", name="Whole")
    # Nothing is created as long as something is wrong.
    for wrong, message in (
        ({"size": "much"}, "The size has to be"),
        ({"new_parent_name": ""}, "Enter a name"),
        ({"new_parent_name": "eggs"}, "exists already"),
    ):
        answer = browser.post(path, data=form | wrong)
        assert message in answer.text
        assert '<option value="new" selected>' in answer.text
    db.rollback()
    assert db.execute(count).scalar_one() == before
    assert product_of(db, MUTTI).info.name == "Peeled tomatoes"

    for _ in range(2):
        moved = browser.post(path, data=form)
        assert moved.headers["location"] == (
            f"/parents/{form['new_parent_id']}?done=product-changed"
        )
    db.rollback()
    assert db.execute(count).scalar_one() == before + 1
    old = stock.get_parent(db, HOUSEHOLD_ID, TOMATOES).parent
    new = stock.get_parent(db, HOUSEHOLD_ID, UUID(form["new_parent_id"])).parent
    assert (new.name, new.count, new.minimum) == ("Peeled", 4, None)
    assert new.default_location_id == old.default_location_id
    assert new.asks_for_expiry == old.asks_for_expiry
    assert old.minimum is not None
    assert product_of(db, MUTTI).info.name == "Whole"

    # Going back and typing another name for it
    again = browser.post(path, data=form | {"new_parent_name": "Something else"})
    assert again.status_code == 409 and "This form was sent before" in again.text
    assert f'value="{form["new_parent_id"]}"' not in again.text.split('name="seen"')[0]


@pytest.mark.usefixtures("spread")
def test_barcodes(browser: TestClient, db: Connection, upstream: Upstream) -> None:
    path = f"/products/{NUTELLA}/barcodes"
    added = browser.post(path, data={"code": "4 006381 333931", "items_per_scan": "6"})
    assert added.headers["location"] == f"/products/{NUTELLA}/edit?done=barcode-saved"
    assert "The barcode was saved." in browser.get(added.headers["location"]).text
    browser.post(path, data={"code": CODE, "items_per_scan": "2"})
    expected = [Barcode(code=CODE, items_per_scan=2), Barcode(code=OTHER_CODE, items_per_scan=6)]
    assert product_of(db, NUTELLA).barcodes == expected

    for form, status, message in (
        ({"code": MUTTI_CODE, "items_per_scan": "3"}, 409, "Another product has this barcode"),
        ({"code": "123", "items_per_scan": "3"}, 422, "This is not a product barcode"),
        ({"code": "12345678", "items_per_scan": "3"}, 422, "was not read correctly"),
        ({"code": CODE, "items_per_scan": "0"}, 422, "Enter how many"),
    ):
        answer = browser.post(path, data=form)
        assert answer.status_code == status
        assert message in answer.text
        assert f'value="{form["code"]}"' in answer.text
        assert f'name="items_per_scan" value="{form["items_per_scan"]}"' in answer.text
    # The form for a new one starts with 1, which must not replace the 6.
    known = {"code": OTHER_CODE, "items_per_scan": "1", "is_new": "true"}
    answer = browser.post(path, data=known)
    assert answer.status_code == 422 and "has this barcode already" in answer.text
    assert product_of(db, NUTELLA).barcodes == expected


@pytest.mark.usefixtures("spread")
def test_new_barcode_is_looked_up(browser: TestClient, db: Connection, upstream: Upstream) -> None:
    path = f"/products/{ORGANIC}/barcodes"
    form = {"code": RECORDED_CODE, "items_per_scan": "1", "is_new": "true"}
    upstream.down = True
    after = browser.post(path, data=form).headers["location"]
    assert "Open Food Facts did not answer." in browser.get(after).text
    product = product_of(db, ORGANIC)
    assert [known.code for known in product.barcodes] == [RECORDED_CODE]
    assert product.looked_up is None

    upstream.down = False
    openfoodfacts.client = openfoodfacts.Client(httpx2.MockTransport(upstream))
    after = browser.post(path, data=form).headers["location"]
    assert "The barcode was saved." in browser.get(after).text
    product = product_of(db, ORGANIC)
    assert product.info.name == "Nutella"
    assert product.info.brand == "Rapunzel"  # Entered here

    # Not one that cannot be stored, and not for a new number of items
    upstream.requests.clear()
    browser.post(path, data=form | {"code": MUTTI_CODE})
    browser.post(path, data={"code": RECORDED_CODE, "items_per_scan": "2"})
    assert upstream.requests == []


@pytest.mark.usefixtures("spread")
def test_remove_barcode(browser: TestClient, db: Connection, upstream: Upstream) -> None:
    products.update_product(
        db, HOUSEHOLD_ID, NUTELLA, ProductUpdate(reset=[ProductField.NAME, ProductField.SIZE])
    )
    browser.post(f"/products/{NUTELLA}/barcodes", data={"code": OTHER_CODE, "items_per_scan": "6"})
    path = f"/products/{NUTELLA}/barcodes/{CODE}/remove"
    assert path in browser.get(f"/products/{NUTELLA}/edit").text
    asks = text(browser.get(path).text)
    assert "has its name, size for this barcode" in asks
    assert f"what is known about {OTHER_CODE} instead" in asks
    assert len(product_of(db, NUTELLA).barcodes) == 2

    after = send_twice(browser, path, {})
    assert "The barcode was removed." in browser.get(after).text
    product = product_of(db, NUTELLA)
    assert product.barcodes == [Barcode(code=OTHER_CODE, items_per_scan=6)]
    assert product.info.name is None and product.info.brand == "Ferrero"
    assert browser.get(path).status_code == 404
    # Another product can have it now, and keeps it if the form is sent once more.
    products.add_barcode(db, HOUSEHOLD_ID, ORGANIC, Barcode(code=CODE))
    browser.post(path)
    assert [known.code for known in product_of(db, ORGANIC).barcodes] == [CODE]
    # The last one can go too.
    browser.post(f"/products/{NUTELLA}/barcodes/{OTHER_CODE}/remove")
    assert product_of(db, NUTELLA).barcodes == []


@pytest.mark.usefixtures("spread")
def test_delete_product(browser: TestClient, db: Connection) -> None:
    assert "4 items are still at home." in browser.get(f"/products/{MUTTI}/delete").text
    refused = browser.post(f"/products/{MUTTI}/delete")
    assert refused.status_code == 409 and "Take them out first." in refused.text

    path = f"/products/{NUTELLA}/delete"
    assert "Its barcode is free again." in browser.get(path).text
    assert exists(db, NUTELLA) == [True]
    after = send_twice(browser, path, {})
    assert after == f"/parents/{SPREAD}?done=product-deleted"
    assert "The product was deleted." in browser.get(after).text
    assert exists(db, NUTELLA, SPREAD, MUTTI) == [False, True, True]

"""Putting in by name or barcode, new products and the inbox, on the web pages."""

import re
from collections.abc import Generator
from datetime import date, timedelta
from html import unescape
from typing import Any
from uuid import UUID, uuid4

import httpx2
import pytest
from conftest import scripts
from fastapi import FastAPI
from fastapi.testclient import TestClient
from httpx2 import Response
from sqlalchemy import Connection, update
from test_lookup import NUTELLA, SPAGHETTI, UNKNOWN, Upstream
from test_web import text
from test_web_changes import SAME_SITE, browser, follow, number_of_events

from tinkeeper import openfoodfacts, products, stock
from tinkeeper.clock import now
from tinkeeper.config import Settings
from tinkeeper.db import transaction
from tinkeeper.demo import CELLAR, FRIDGE, HOUSEHOLD_ID, PANTRY, USER_ID, demo_id
from tinkeeper.errors import ErrorCode, TinkeeperError
from tinkeeper.models import (
    Barcode,
    InboxCreate,
    PackageLook,
    ParentSummary,
    Product,
    ProductInfo,
    ProductUpdate,
    SizeUnit,
    User,
)
from tinkeeper.schema import inbox

__all__ = ["browser"]

TOMATOES, CHERRIES = demo_id("Canned tomatoes"), demo_id("Cherries")
MUTTI, MUTTI_CODE = demo_id("Mutti Peeled tomatoes"), "4000000000044"
SHOP_ONLY = "2012345678903"
DEMO = User(id=USER_ID, name="Demo", is_admin=False)


@pytest.fixture(autouse=True)
def upstream(monkeypatch: pytest.MonkeyPatch) -> Upstream:
    upstream = Upstream()
    client = openfoodfacts.Client(httpx2.MockTransport(upstream))
    monkeypatch.setattr(openfoodfacts, "client", client)
    return upstream


@pytest.fixture
def waiting(db: Connection) -> Generator[UUID]:
    yield scan(db, NUTELLA, scans=2, location_id=FRIDGE, expires_on=date(2027, 5, 1))


def scan(db: Connection, code: str, scans: int = 1, **values: Any) -> UUID:
    item = InboxCreate(id=uuid4(), code=code, scans=scans, **values)
    return stock.add_to_inbox(db, HOUSEHOLD_ID, DEMO, item).id


def fields(html: str) -> dict[str, str]:
    """What a browser would send if nothing is changed."""
    form = re.search(
        r'<form[^>]* method="post" action="/(?:products/new|inbox).*?</form>', html, re.S
    )
    assert form
    result: dict[str, str] = {}
    for tag in re.findall(r"<input[^>]*>", form[0]):
        found = dict(re.findall(r'(\w+)="([^"]*)"', tag))
        if found.get("type") not in ("radio", "checkbox") or " checked" in tag:
            result[found["name"]] = unescape(found.get("value", ""))
    for name, options in re.findall(r'<select[^>]* name="(\w+)".*?>(.*?)</select>', form[0], re.S):
        values = re.findall(r'<option value="([^"]*)"[^>]* selected', options)
        first = re.findall(r'<option value="([^"]*)"', options)
        result[name] = (values or first)[0]
    return result


def parents(db: Connection) -> dict[str, tuple[ParentSummary, list[Product]]]:
    db.rollback()
    entries = stock.list_products(db, HOUSEHOLD_ID).parents
    return {entry.parent.name: (entry.parent, entry.products) for entry in entries}


def items(html: str) -> list[str]:
    """The scans a form is about."""
    return re.findall(r'name="items" value="([^"]*)"', html)


def refused(response: Response, status_code: int, message: str) -> dict[str, str]:
    """The form that is shown again."""
    assert response.status_code == status_code, text(response.text)
    assert 'role="alert"' in response.text
    assert message in text(response.text)
    return fields(response.text)


def fail_once(monkeypatch: pytest.MonkeyPatch, function: str, module: Any = stock) -> None:
    """As if the server stopped before this."""
    original = getattr(module, function)

    def failing(*args: Any) -> Any:
        monkeypatch.setattr(module, function, original)
        raise TinkeeperError(ErrorCode.CANNOT_UNDO, "Something came in between")

    monkeypatch.setattr(module, function, failing)


# Finding what to put in


def test_put_in_by_name(browser: TestClient) -> None:
    page = browser.get("/put-in").text
    assert re.search(r'<input id="q"[^>]* autofocus', page)

    page = browser.get("/put-in", params={"q": " tomato "}).text
    assert "Canned tomatoes" in page and "Chickpeas" not in page
    assert f'href="/products/{MUTTI}/add"' in page
    assert f'href="/products/new?parent={TOMATOES}"' in page
    assert 'href="/products/new?name=tomato"' in page
    # There is a parent product with this name.
    assert "New product: " not in browser.get("/put-in?q=canned TOMATOES").text

    page = browser.get("/put-in", params={"q": 'Salt & "pepper" <b>'}).text
    assert "0 found for" in page and "<b>" not in page
    assert "/products/new?name=Salt+%26+%22pepper%22+%3Cb%3E" in page


def test_put_in_by_barcode(browser: TestClient, db: Connection, upstream: Upstream) -> None:
    for typed in (MUTTI_CODE, "4 000000 000044", f"0{MUTTI_CODE}"):
        page = browser.get("/put-in", params={"q": typed}, follow_redirects=True)
        assert page.url.path == f"/products/{MUTTI}/add"
        assert 'name="count" value="1"' in page.text
    products.add_barcode(db, HOUSEHOLD_ID, MUTTI, Barcode(code=MUTTI_CODE, items_per_scan=6))
    page = browser.get(f"/put-in?q={MUTTI_CODE}", follow_redirects=True).text
    assert 'name="count" value="6"' in page
    assert upstream.requests == []
    assert browser.get(f"/products/{MUTTI}/add?count=0").status_code == 422


@pytest.mark.parametrize(
    "typed", ["4000000000045", "40000000000441", "400000000", "012345678901234"]
)
def test_wrong_digits(browser: TestClient, typed: str) -> None:
    answer = browser.get("/put-in", params={"q": typed})
    assert answer.status_code == 422
    assert "This is not a complete barcode. Check the digits." in answer.text
    assert f'value="{typed}"' in answer.text
    assert "Check the digits." in browser.get(f"/products/new?code={typed}").text


def test_barcode_of_a_shop(browser: TestClient, upstream: Upstream) -> None:
    page = browser.get(f"/put-in?q={SHOP_ONLY}").text
    assert "only means something in one shop" in page
    assert 'name="q" value=""' in page
    page = browser.get(f"/products/new?code={SHOP_ONLY}").text
    assert "only means something in one shop" in page
    assert "code" not in fields(page)
    sent = browser.post("/products/new", data=fields(page) | {"code": SHOP_ONLY, "name": "Ham"})
    assert sent.status_code == 422
    assert upstream.requests == []


# New products


def test_new_product_that_is_found(browser: TestClient, db: Connection) -> None:
    page = browser.get(f"/put-in?q={NUTELLA}", follow_redirects=True).text
    assert "Found in Open Food Facts" in page
    form = fields(page)
    assert (form["name"], form["brand"], form["into"]) == ("Nutella", "Ferrero", "")
    refused(browser.post("/products/new", data=form), 422, "Choose what it is.")

    changes = {"into": "new", "brand": "", "count": "2", "items_per_scan": "3"}
    settings = {"default_location_id": str(FRIDGE), "minimum": "1.5", "minimum_unit": "kg"}
    page = follow(browser, browser.post("/products/new", data=form | changes | settings))
    assert "Put in 2 Nutella Undo" in text(page)
    parent, (product,) = parents(db)["Nutella"]
    assert parent.minimum and parent.minimum.value == 1500
    assert product.barcodes == [Barcode(code=NUTELLA, items_per_scan=3)]
    # Only what is different is kept here.
    assert product.edited_fields == ["brand"]
    assert product.info.brand is None and product.info.size
    # Where it is usually kept
    assert [(lot.location_id, lot.count) for lot in product.lots] == [(FRIDGE, 2)]


def test_new_product_that_is_not_found(
    browser: TestClient,
    db: Connection,
    settings: Settings,
    upstream: Upstream,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    page = browser.get(f"/products/new?code={UNKNOWN}").text
    assert "Open Food Facts does not know this barcode" in page
    upstream.down = True
    page = browser.get(f"/products/new?code={SPAGHETTI}").text
    assert "Open Food Facts could not be asked just now" in page

    # Meanwhile it is found out what it is. That was not in the form, so it is not removed.
    form = fields(page) | {"into": "new", "name": "Pasta"}
    reachable = openfoodfacts.Client(httpx2.MockTransport(Upstream()))
    monkeypatch.setattr(openfoodfacts, "client", reachable)
    assert products.look_up(db, HOUSEHOLD_ID, settings, SPAGHETTI).info
    follow(browser, browser.post("/products/new", data=form))
    _, (product,) = parents(db)["Pasta"]
    assert product.edited_fields == ["name"]
    assert product.info.name == "Pasta" and product.info.brand == "Barilla"


def test_waiting_until_there_is_a_contact_address(
    browser: TestClient, settings: Settings, upstream: Upstream, waiting: UUID
) -> None:
    address, settings.openfoodfacts_contact = settings.openfoodfacts_contact, None
    page = browser.get(f"/inbox/{waiting}").text
    assert "Open Food Facts could not be asked just now" in page
    # Members cannot change it, so they are not told about it.
    assert "CONTACT" not in page
    assert upstream.requests == []
    settings.openfoodfacts_contact = address
    assert fields(browser.get(f"/inbox/{waiting}").text)["name"] == "Nutella"


def test_new_product_by_name(browser: TestClient, db: Connection) -> None:
    form = fields(browser.get("/products/new?name=Bananas").text)
    assert (form["into"], form["parent_name"], form["name"]) == ("new", "Bananas", "")
    form |= {"asks_for_weight": "true", "weight": "820", "expires_on": "2027-01-02"}
    page = text(follow(browser, browser.post("/products/new", data=form)))
    assert "Put in 1 Bananas (820 g)" in page
    parent, (product,) = parents(db)["Bananas"]
    assert parent.asks_for_weight
    assert product.barcodes == [] and product.info == ProductInfo()


def test_new_product_of_a_parent_product(browser: TestClient, db: Connection) -> None:
    form = fields(browser.get(f"/products/new?parent={TOMATOES}").text)
    assert form["into"] == str(TOMATOES)
    # The parent product does not ask for a weight, so the field was hidden.
    form |= {"name": "Whole", "size": "0.8", "size_unit": "kg", "weight": "5", "shape": "jar"}
    page = text(follow(browser, browser.post("/products/new", data=form)))
    assert "Put in 1 Whole Undo" in page
    (product,) = [p for p in parents(db)["Canned tomatoes"][1] if p.info.name == "Whole"]
    assert product.info.size and (product.info.size.value, product.info.size.unit) == (
        800,
        SizeUnit.GRAM,
    )
    assert product.info.shape == "jar"
    assert product.lots[0].weight is None
    assert browser.get(f"/products/new?parent={uuid4()}").status_code == 404
    assert browser.get("/products/new?parent=x").status_code == 422


def test_suggested_parent_product(browser: TestClient) -> None:
    form = {"into": "new", "parent_name": "Nutella"}
    page = browser.get(f"/products/new?code={NUTELLA}").text
    browser.post("/products/new", data=fields(page) | form | {"code": ""})
    page = browser.get(f"/products/new?code={NUTELLA}").text
    assert "“Nutella” is a suggestion" in text(page)
    assert fields(page)["into"] == re.findall(r'value="([^"]*)" selected>Nutella<', page)[0]


def test_product_without_stock(browser: TestClient, db: Connection) -> None:
    before = number_of_events(db)
    form = fields(browser.get("/products/new?name=Salt").text) | {"without_stock": "true"}
    page = text(follow(browser, browser.post("/products/new", data=form)))
    assert "The product was created." in page
    follow(browser, browser.post("/products/new", data=form))
    after = parents(db)
    _, (product,) = after["Salt"]
    assert product.count == 0
    assert number_of_events(db) == before

    # Going back and typing another product must not turn the first one into it.
    other = form | {"parent_name": "Rice", "name": "Basmati", "without_stock": ""}
    refused(browser.post("/products/new", data=other), 409, "This form was sent before")
    assert parents(db) == after


@pytest.mark.parametrize(
    ("wrong", "message"),
    [
        ({"parent_name": ""}, "Give the product or its parent product a name."),
        ({"count": "0"}, "Enter how many"),
        ({"items_per_scan": "x"}, "Enter the items per barcode"),
        ({"expires_on": "tomorrow"}, "Enter the expiry date"),
        ({"asks_for_weight": "true", "weight": "much"}, "Enter the weight"),
        ({"minimum": "few"}, "The minimum has to be a number"),
        ({"size": "big"}, "The size has to be a number"),
        ({"into": "something"}, "Choose what it is."),
        ({"location_id": "there"}, "Choose a location."),
    ],
)
def test_mistakes_store_nothing(
    browser: TestClient, db: Connection, wrong: dict[str, str], message: str
) -> None:
    before = parents(db)
    form = fields(browser.get(f"/products/new?code={UNKNOWN}&name=Rice").text)
    form |= {"brand": "Uncle <b>", "location_id": str(CELLAR)}
    sent = form | wrong
    again = refused(browser.post("/products/new", data=sent), 422, message)
    assert {key: again.get(key, "") for key in sent if key not in ("into", "location_id")} == {
        key: value for key, value in sent.items() if key not in ("into", "location_id")
    }
    assert parents(db) == before
    # The same form, corrected
    follow(browser, browser.post("/products/new", data=again | form))
    assert parents(db)["Rice"][0].count == 1


def test_name_that_exists(browser: TestClient, db: Connection) -> None:
    before = parents(db)
    form = fields(browser.get(f"/products/new?code={UNKNOWN}").text)
    form |= {"into": "new", "name": "canned TOMATOES"}
    answer = browser.post("/products/new", data=form)
    again = refused(answer, 409, "“Canned tomatoes” exists already and is now chosen.")
    assert again == form | {"into": str(TOMATOES)}
    assert parents(db) == before
    follow(browser, browser.post("/products/new", data=again))
    assert len(parents(db)["Canned tomatoes"][1]) == 3


def test_barcode_that_is_taken(browser: TestClient, db: Connection) -> None:
    form = fields(browser.get(f"/products/new?code={UNKNOWN}&name=Rice").text)
    products.add_barcode(db, HOUSEHOLD_ID, MUTTI, Barcode(code=UNKNOWN, items_per_scan=6))
    answer = browser.post("/products/new", data=form)
    refused(answer, 409, "Another product has this barcode")
    assert f'href="/products/{MUTTI}/add?count=6"' in answer.text
    assert "Rice" not in parents(db)


def test_new_product_with_a_color(browser: TestClient, db: Connection) -> None:
    form = fields(browser.get(f"/products/new?code={NUTELLA}").text)
    assert (form["shape"], form["look"]) == ("jar", "auto")
    form |= {"into": "new", "look": "jar/berry"}
    for _ in range(2):
        assert browser.post("/products/new", data=form).status_code == 303
    (product,) = parents(db)["Nutella"][1]
    assert product.info.look == PackageLook(drawing="jar", palette="berry")
    assert 'class="package berry"' in browser.get("/").text

    # The colour of a shape that was chosen before
    form = fields(browser.get("/products/new?name=Rice").text)
    assert "look" not in form
    form |= {"shape": "bag", "look": "jar/berry"}
    for _ in range(2):
        assert browser.post("/products/new", data=form).status_code == 303
    (product,) = parents(db)["Rice"][1]
    assert product.info.look is None


def test_inbox_draws_what_is_known_by_now(
    browser: TestClient, db: Connection, waiting: UUID
) -> None:
    look = PackageLook(drawing="tin", palette="navy")
    products.update_product(db, HOUSEHOLD_ID, MUTTI, ProductUpdate(edits=ProductInfo(look=look)))
    assert 'class="package navy"' not in browser.get("/inbox").text
    products.add_barcode(db, HOUSEHOLD_ID, MUTTI, Barcode(code=NUTELLA))
    assert 'class="package navy"' in browser.get("/inbox").text


def test_new_product_sent_twice(browser: TestClient, db: Connection) -> None:
    before = number_of_events(db)
    form = fields(browser.get(f"/products/new?code={NUTELLA}").text)
    # A size that is shown in another way than it was typed, and a field that was emptied
    form |= {"into": "new", "brand": "", "size": "1000", "minimum": "1000", "minimum_unit": "g"}
    first = browser.post("/products/new", data=form)
    after = parents(db)
    second = browser.post("/products/new", data=form)
    assert first.headers["location"] == second.headers["location"]
    assert parents(db) == after
    assert number_of_events(db) == before + 1

    # Going back and sending something else
    for change in (
        {"name": "Mine"},
        {"count": "2"},
        {"minimum": "2"},
        {"items_per_scan": "2"},
        {"into": str(TOMATOES)},
    ):
        again = refused(
            browser.post("/products/new", data=form | change), 409, "This form was sent before"
        )
        assert not {again["id"], again["parent_id"], again["product_id"]} & set(form.values())
    assert parents(db) == after


@pytest.mark.parametrize("step", ["create_product", "update_product", "record_event"])
def test_all_or_nothing(
    browser: TestClient, db: Connection, monkeypatch: pytest.MonkeyPatch, step: str
) -> None:
    before = parents(db)
    form = fields(browser.get(f"/products/new?code={NUTELLA}").text)
    form |= {"into": "new", "parent_name": "Spread", "brand": ""}
    fail_once(monkeypatch, step, stock if step == "record_event" else products)
    again = refused(browser.post("/products/new", data=form), 409, "Something came in between")
    assert again == form
    assert parents(db) == before

    follow(browser, browser.post("/products/new", data=again | {"parent_name": "Spreads"}))
    after = parents(db)
    assert after.keys() - before.keys() == {"Spreads"}
    _, (product,) = after["Spreads"]
    assert (product.info.name, product.info.brand, product.count) == ("Nutella", None, 1)


def test_size_or_weight(browser: TestClient, db: Connection) -> None:
    form = fields(browser.get(f"/products/new?parent={CHERRIES}").text)
    form |= {"name": "Tray", "size": "500", "weight": "480"}
    refused(browser.post("/products/new", data=form), 422, "Enter the size or the weight")
    follow(browser, browser.post("/products/new", data=form | {"weight": ""}))


def test_parent_name_of_spaces(browser: TestClient, db: Connection) -> None:
    form = fields(browser.get("/products/new").text)
    form |= {"into": "new", "parent_name": "   ", "name": "canned tomatoes", "brand": "Mine"}
    again = refused(browser.post("/products/new", data=form), 409, "is now chosen")
    assert again["into"] == str(TOMATOES) and again["brand"] == "Mine"


def test_short_barcode(browser: TestClient, db: Connection) -> None:
    """A handheld scanner can send UPC-E as it is printed."""
    products.add_barcode(db, HOUSEHOLD_ID, MUTTI, Barcode(code="0042100005264"))
    page = browser.get("/put-in?q=04252614", follow_redirects=True)
    assert page.url.path == f"/products/{MUTTI}/add"


def test_another_parent_product_the_second_time(
    browser: TestClient, db: Connection, monkeypatch: pytest.MonkeyPatch
) -> None:
    form = fields(browser.get(f"/products/new?parent={CHERRIES}").text) | {"name": "Whole"}
    fail_once(monkeypatch, "record_event")
    refused(browser.post("/products/new", data=form), 409, "Something came in between")
    follow(browser, browser.post("/products/new", data=form | {"into": str(TOMATOES)}))
    after = parents(db)
    assert len(after["Cherries"][1]) == 1
    assert "Whole" in [product.info.name for product in after["Canned tomatoes"][1]]


# The inbox


def test_inbox(browser: TestClient, db: Connection, settings: Settings, waiting: UUID) -> None:
    products.look_up(db, HOUSEHOLD_ID, settings, NUTELLA)
    page = browser.get("/inbox").text
    row = text(re.findall(r'<ul class="rows">.*?</ul>', page, re.S)[0])
    assert "Nutella Ferrero, 400 g Barcode 3017620422003 Scanned 2 times by Demo" in row
    assert "For Fridge Expiry date 1 May 2027" in row
    assert f'href="/inbox/{waiting}"' in page
    assert 'href="/inbox"' in browser.get("/").text


def test_sort_out_as_a_new_product(browser: TestClient, db: Connection, waiting: UUID) -> None:
    scan(db, UNKNOWN)
    form = fields(browser.get(f"/inbox/{waiting}").text)
    assert (form["name"], form["location_id"]) == ("Nutella", str(FRIDGE))
    assert form["expires_on"] == "2027-05-01"
    form |= {"into": "new", "items_per_scan": "3"}
    sent, again = (browser.post(f"/inbox/{waiting}", data=form) for _ in range(2))
    # Something else waits.
    assert sent.headers["location"] == f"/inbox?changed={form['id']}"
    assert again.headers["location"] == sent.headers["location"]
    page = follow(browser, sent)
    assert "Put in 6 Ferrero Nutella Undo" in text(page)
    assert str(waiting) not in page
    parent, (product,) = parents(db)["Nutella"]
    assert (parent.count, parent.default_location_id) == (6, FRIDGE)
    assert product.lots[0].expires_on == date(2027, 5, 1)

    answer = browser.post(f"/inbox/{waiting}", data=form | {"name": "Mine"})
    assert answer.status_code == 409 and "This form was sent before" in answer.text
    answer = browser.get(f"/inbox/{waiting}")
    assert answer.status_code == 409 and "not waiting any more" in answer.text

    # Undoing it puts it back.
    undo = re.findall(r'action="(/events/[^"]*/undo)"', page)[0]
    follow(browser, browser.post(undo, data={"id": str(uuid4())}))
    assert str(waiting) in browser.get("/inbox").text


def test_sort_out_as_an_existing_product(browser: TestClient, db: Connection) -> None:
    item = scan(db, UNKNOWN)
    page = browser.get(f"/inbox/{item}").text
    assert re.search(f'<option value="{MUTTI}" class="known">Mutti Peeled tomatoes, 400 g<', page)
    assert "Canned tomatoes: new product" in page
    form = fields(page) | {"into": str(MUTTI), "items_per_scan": "2", "weight": "5"}
    sent = browser.post(f"/inbox/{item}", data=form)
    assert sent.headers["location"] == f"/parents/{TOMATOES}?changed={form['id']}"
    (product,) = products.get_products(db, HOUSEHOLD_ID, [MUTTI])
    assert product.barcodes[1:] == [Barcode(code=UNKNOWN, items_per_scan=2)]
    assert product.count == 6
    # Where it is usually kept, without a weight, because it has a size
    assert (PANTRY, None, None, 2) in [
        (lot.location_id, lot.expires_on, lot.weight, lot.count) for lot in product.lots
    ]


def test_sort_out_what_is_weighed(browser: TestClient, db: Connection) -> None:
    item = scan(db, UNKNOWN)
    form = fields(browser.get(f"/inbox/{item}").text)
    form |= {"into": str(demo_id("Bag of cherries")), "weight": "much"}
    again = refused(browser.post(f"/inbox/{item}", data=form), 422, "Enter the weight")
    page = text(follow(browser, browser.post(f"/inbox/{item}", data=again | {"weight": "700"})))
    assert "Put in 1 Bag of cherries (700 g)" in page


def test_sort_out_what_is_known_by_now(browser: TestClient, db: Connection, waiting: UUID) -> None:
    form = fields(browser.get(f"/inbox/{waiting}").text) | {"into": "new"}
    products.add_barcode(db, HOUSEHOLD_ID, MUTTI, Barcode(code=NUTELLA, items_per_scan=4))
    answer = browser.post(f"/inbox/{waiting}", data=form)
    again = refused(answer, 409, "A product has this barcode by now.")
    assert "Nutella" not in parents(db)
    assert (again["into"], again["items_per_scan"]) == (str(MUTTI), "4")
    assert again["expires_on"] == "2027-05-01"

    page = browser.get(f"/inbox/{waiting}").text
    assert "This is the barcode of Mutti Peeled tomatoes" in text(page)
    assert "<select" in page and 'id="into"' not in page
    assert fields(page)["into"] == str(MUTTI)
    page = text(follow(browser, browser.post(f"/inbox/{waiting}", data=again)))
    assert "Put in 8 Mutti Peeled tomatoes" in page


def test_sorting_out_is_all_or_nothing(
    browser: TestClient, db: Connection, monkeypatch: pytest.MonkeyPatch, waiting: UUID
) -> None:
    form = fields(browser.get(f"/inbox/{waiting}").text) | {"into": "new"}
    fail_once(monkeypatch, "resolve_inbox_item")
    before = parents(db)
    refused(browser.post(f"/inbox/{waiting}", data=form), 409, "Something came in between")
    assert parents(db) == before
    page = text(follow(browser, browser.post(f"/inbox/{waiting}", data=form | {"name": "Mine"})))
    assert "Put in 2 Ferrero Mine" in page
    # The new parent product has no name of its own, so it follows that of the product.
    assert "Nutella" not in parents(db) and len(parents(db)["Mine"][1]) == 1


def test_sorted_out_by_someone_else(browser: TestClient, db: Connection, waiting: UUID) -> None:
    form = fields(browser.get(f"/inbox/{waiting}").text) | {"into": "new"}
    stock.discard_inbox_item(db, HOUSEHOLD_ID, waiting)
    before = parents(db)
    for answer in (
        browser.post(f"/inbox/{waiting}", data=form),
        browser.get(f"/inbox/{waiting}"),
        browser.get(f"/inbox/{waiting}/discard"),
    ):
        assert answer.status_code == 409
        assert "This scan is not waiting any more." in answer.text
        assert "<h1>To sort out</h1>" in answer.text
    assert parents(db) == before


def test_discard(browser: TestClient, db: Connection, waiting: UUID) -> None:
    page = text(browser.get(f"/inbox/{waiting}/discard").text)
    assert "This cannot be undone." in page
    assert str(waiting) in browser.get("/inbox").text
    for _ in range(2):
        page = text(follow(browser, browser.post(f"/inbox/{waiting}/discard")))
    assert "The scans were discarded." in page and "Nothing to sort out." in page
    db.rollback()
    assert db.execute(inbox.select().where(inbox.c.household_id == HOUSEHOLD_ID)).one().discarded_at


# Several scans of the same barcode


@pytest.fixture
def several(db: Connection, waiting: UUID) -> list[UUID]:
    """Three times the same product with different dates, and something else in between."""
    scan(db, UNKNOWN)
    second = scan(db, NUTELLA, location_id=CELLAR, expires_on=date(2027, 8, 1))
    result = [waiting, second, scan(db, NUTELLA)]
    with transaction(db):  # Not all in the same second, which has no order
        for minutes, item in enumerate(result):
            created_at = now() - timedelta(minutes=60 - minutes)
            db.execute(update(inbox).where(inbox.c.id == item).values(created_at=created_at))
    return result


def lots(db: Connection, name: str) -> list[tuple[UUID, date | None, int]]:
    (product,) = parents(db)[name][1]
    return [(lot.location_id, lot.expires_on, lot.count) for lot in product.lots]


def test_scans_of_a_barcode_are_one_entry(
    app: FastAPI, browser: TestClient, db: Connection, several: list[UUID]
) -> None:
    page = browser.get("/inbox").text
    rows = [text(row) for row in re.findall(r"<li>\s*<span class=\"stand.*?</li>", page, re.S)]
    assert len(rows) == 2
    assert "Scanned 4 times by Demo" in rows[0] and "For Fridge" in rows[0]
    assert "Expiry dates 1 May 2027, 1 Aug 2027" in rows[0]
    # Each of them leads to all.
    for item in several:
        assert items(browser.get(f"/inbox/{item}").text) == [str(i) for i in several]


def test_sort_out_several_scans(browser: TestClient, db: Connection, several: list[UUID]) -> None:
    before = number_of_events(db)
    page = browser.get(f"/inbox/{several[0]}").text
    assert "1 May 2027 (2), 1 Aug 2027 (1), no date (1)" in text(page)
    form = fields(page) | {"items": items(page), "into": "new", "items_per_scan": "2"}
    assert form["as_scanned"] == "true"
    # What is scanned meanwhile was not on the page.
    later = scan(db, NUTELLA)
    sent, again = (browser.post(f"/inbox/{several[0]}", data=form) for _ in range(2))
    assert sent.headers["location"] == again.headers["location"]
    assert number_of_events(db) == before + 3
    assert lots(db, "Nutella") == [
        (FRIDGE, date(2027, 5, 1), 4),
        (FRIDGE, date(2027, 8, 1), 2),
        (FRIDGE, None, 2),
    ]
    page = follow(browser, sent)
    assert text(page).count("Undo") == 3 and text(page).count("Put in 2 Ferrero Nutella") == 2
    assert f'href="/inbox/{later}"' in page

    # Each can be undone, and then waits again.
    undo = re.findall(r'action="(/events/[^"]*/undo)"', page)[0]
    follow(browser, browser.post(undo, data={"id": str(uuid4())}))
    assert len(items(browser.get(f"/inbox/{later}").text)) == 2


def test_one_date_for_several_scans(
    browser: TestClient, db: Connection, several: list[UUID]
) -> None:
    page = browser.get(f"/inbox/{several[1]}").text
    form = fields(page) | {"items": items(page), "into": "new", "expires_on": "2027-09-09"}
    del form["as_scanned"]
    again = refused(
        browser.post(f"/inbox/{several[1]}", data=form | {"items_per_scan": "x"}),
        422,
        "Enter the items per barcode",
    )
    assert "as_scanned" not in again and again["expires_on"] == "2027-09-09"
    follow(browser, browser.post(f"/inbox/{several[1]}", data=form))
    assert lots(db, "Nutella") == [(FRIDGE, date(2027, 9, 9), 4)]


def test_some_scans_are_sorted_out_by_someone_else(
    browser: TestClient, db: Connection, several: list[UUID]
) -> None:
    page = browser.get(f"/inbox/{several[0]}").text
    form = fields(page) | {"items": items(page), "into": "new"}
    before = parents(db)
    for item in (several[0], several[2]):
        stock.discard_inbox_item(db, HOUSEHOLD_ID, item)
    answer = browser.post(f"/inbox/{several[0]}", data=form)
    left = refused(answer, 409, "Some of these scans are not waiting any more.")
    assert parents(db) == before
    assert items(answer.text) == [str(several[1])]
    assert left["expires_on"] == "2027-08-01" and "as_scanned" not in left
    follow(browser, browser.post(f"/inbox/{several[1]}", data=left))
    assert lots(db, "Nutella") == [(FRIDGE, date(2027, 8, 1), 1)]


def test_several_scans_are_all_or_nothing(
    browser: TestClient, db: Connection, monkeypatch: pytest.MonkeyPatch, several: list[UUID]
) -> None:
    before, events = parents(db), number_of_events(db)
    page = browser.get(f"/inbox/{several[0]}").text
    form = fields(page) | {"items": items(page), "into": "new"}
    original = stock.resolve_inbox_item

    def failing(*args: Any) -> Any:
        if args[3] == several[2]:
            raise TinkeeperError(ErrorCode.CANNOT_UNDO, "Something came in between")
        return original(*args)

    with monkeypatch.context() as patch:
        patch.setattr(stock, "resolve_inbox_item", failing)
        refused(browser.post(f"/inbox/{several[0]}", data=form), 409, "Something came in between")
    assert parents(db) == before and number_of_events(db) == events
    follow(browser, browser.post(f"/inbox/{several[0]}", data=form))
    assert number_of_events(db) == events + 3


def test_scans_of_another_barcode(browser: TestClient, db: Connection, several: list[UUID]) -> None:
    other = next(i.id for i in stock.list_inbox(db, HOUSEHOLD_ID) if i.code == UNKNOWN)
    form = fields(browser.get(f"/inbox/{several[0]}").text)
    form |= {"into": "new", "items": [str(several[0]), str(other)]}
    for path in (f"/inbox/{several[0]}", f"/inbox/{several[0]}/discard"):
        assert browser.post(path, data=form).status_code == 404
    db.rollback()
    assert len(stock.list_inbox(db, HOUSEHOLD_ID)) == 4


def test_discard_several_scans(browser: TestClient, db: Connection, several: list[UUID]) -> None:
    page = browser.get(f"/inbox/{several[2]}/discard").text
    assert "scanned 4 times by Demo" in text(page)
    later = scan(db, NUTELLA)
    form = {"items": items(page)}
    page = text(follow(browser, browser.post(f"/inbox/{several[2]}/discard", data=form)))
    assert "The scans were discarded." in page
    db.rollback()
    assert [i.id for i in stock.list_inbox(db, HOUSEHOLD_ID) if i.code == NUTELLA] == [later]


@pytest.mark.parametrize("path", ["/products/new", "/inbox/{id}", "/inbox/{id}/discard"])
def test_who_can_send_forms(
    app: FastAPI, browser: TestClient, db: Connection, waiting: UUID, path: str
) -> None:
    path = path.format(id=waiting)
    form = {key: str(uuid4()) for key in ("id", "parent_id", "product_id")}
    form |= {"into": "new", "name": "Rice", "count": "1", "items_per_scan": "1"}
    form |= {"default_location_id": str(PANTRY)}
    before = parents(db)
    with TestClient(app, headers=SAME_SITE, follow_redirects=False) as stranger:
        for page in ("/put-in", "/products/new", "/inbox", f"/inbox/{waiting}"):
            assert stranger.get(page).headers["location"] == "/login"
        assert stranger.post(path, data=form).headers["location"] == "/login"
    evil = {"Origin": "https://evil.example"}
    assert browser.post(path, data=form, headers=evil).status_code == 403
    assert parents(db) == before
    assert len(stock.list_inbox(db, HOUSEHOLD_ID)) == 1
    assert browser.post(path, data=form).status_code == 303


def test_no_styles_or_scripts(browser: TestClient, waiting: UUID) -> None:
    for path in ("/put-in?q=c", "/products/new", "/inbox", f"/inbox/{waiting}"):
        page = browser.get(path).text
        assert scripts(page) == ["app.js"] and "style=" not in page

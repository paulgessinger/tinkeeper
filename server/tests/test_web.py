"""The pages everyone can see: stock, parent products and history."""

import json
import re
import runpy
import shutil
from collections.abc import Generator
from datetime import date, timedelta
from pathlib import Path
from uuid import UUID, uuid4

import pytest
from conftest import TODAY, lot_of, scripts
from fastapi import FastAPI
from fastapi.testclient import TestClient
from sqlalchemy import Connection, delete, insert, select, update

from tinkeeper import presentation, schema
from tinkeeper.clock import now
from tinkeeper.db import transaction
from tinkeeper.demo import CELLAR, FREEZER, HOUSEHOLD_ID, PANTRY, USER_ID, demo_id
from tinkeeper.models import (
    AddRequest,
    CorrectRequest,
    EventRequest,
    Minimum,
    MinimumUnit,
    MoveRequest,
    Package,
    PackageLook,
    PackageShape,
    ParentCreate,
    ParentSummary,
    ParentUpdate,
    SetExpiryRequest,
    SetWeightRequest,
    Size,
    SizeUnit,
    TakeRequest,
    UndoRequest,
    User,
)
from tinkeeper.presentation import full_date
from tinkeeper.products import delete_product
from tinkeeper.routes import pages
from tinkeeper.routes.web import ICON_TYPES, ICONS
from tinkeeper.schema import lots
from tinkeeper.stock import create_parent, delete_parent, record_event, update_parent

SAME_SITE = {"Origin": "http://testserver"}
DEMO = User(id=USER_ID, name="Demo", is_admin=False)
TOMATOES = demo_id("Canned tomatoes")
MUTTI = demo_id("Mutti Peeled tomatoes")
REPOSITORY = Path(__file__).parents[2]
BRAND = REPOSITORY / "brand/web"


@pytest.fixture
def browser(app: FastAPI, db: Connection) -> Generator[TestClient]:
    """Signed in as a regular user."""
    with TestClient(app, follow_redirects=False) as client:
        assert (
            client.post(
                "/login", data={"name": "Ada", "household": "Demo"}, headers=SAME_SITE
            ).status_code
            == 303
        )
        yield client


def text(html: str) -> str:
    """What is read out: without tags, drawings and extra spaces."""
    html = re.sub(r"<svg.*?</svg>", "", html, flags=re.DOTALL)
    return " ".join(re.sub(r"<[^>]*>", " ", html).split())


def rows(html: str) -> dict[str, str]:
    """The parent products listed, by name, with their HTML."""
    found = re.search(r'<ul class="shelves">(.*?)</ul>', html, re.DOTALL)
    if found is None:
        return {}
    items = re.findall(r"<li>.*?</li>", found[1], re.DOTALL)
    return {re.findall(r'class="name">(.*?)<', item)[0]: item for item in items}


def change(db: Connection, request: EventRequest) -> None:
    record_event(db, HOUSEHOLD_ID, DEMO, request)
    db.rollback()


def take(count: int = 1) -> TakeRequest:
    return TakeRequest(type="use", id=uuid4(), lot_id=lot_of(5, 0), count=count)


# Stock


def test_home(browser: TestClient) -> None:
    page = browser.get("/")
    assert page.status_code == 200
    found = rows(page.text)
    assert list(found)[:3] == ["Apple juice", "Canned tomatoes", "Cherries"]
    assert len(found) == 11
    # Weights and pieces, but not the sizes that are the same every time.
    assert text(found["Cherries"]) == "Cherries Freezer, Pantry, 1.88 kg 4 at home"
    assert text(found["Duck eggs"]) == "Duck eggs Pantry, 6 pieces 1 at home"
    assert text(found["Canned tomatoes"]) == "Canned tomatoes Cellar, Pantry, 2 products 7 at home"
    assert text(found["Spaghetti"]) == "Spaghetti Pantry, keep 4 2 at home"
    assert found["Spaghetti"].count('#tall-box"') == 2
    assert found["Spaghetti"].count('#tall-box-missing"') == 2
    assert f'href="/parents/{TOMATOES}"' in found["Canned tomatoes"]
    assert "waiting" not in page.text
    assert "Ada" in page.text and "(administrator)" not in page.text
    assert "/server" not in page.text


def test_reading_changes_nothing(browser: TestClient) -> None:
    for path in ("/", f"/parents/{TOMATOES}", "/history"):
        assert browser.post(path, headers=SAME_SITE).status_code == 405


def test_use_soon(browser: TestClient, db: Connection) -> None:
    today = presentation.today()
    with transaction(db):
        db.execute(update(schema.lots).values(expires_on=None).where(schema.lots.c.count == 6))
        for number, days in ((8, -1), (9, 3)):
            db.execute(
                update(schema.lots)
                .where(schema.lots.c.id == lot_of(number, 0))
                .values(expires_on=today + timedelta(days=days))
            )
    page = browser.get("/").text
    assert "Use soon" in page
    section = text(page.split("Use soon")[1])
    yesterday = today - timedelta(days=1)
    eggs = f"Expired {yesterday.day} {yesterday:%b} Eggs"
    assert eggs in section
    assert section.index(eggs) < section.index(
        f"{presentation.day(today + timedelta(days=3))} Tortilla wraps"
    )
    assert "Use soon" not in browser.get("/", params={"low": "true"}).text


def test_filters(browser: TestClient) -> None:
    page = browser.get("/").text
    assert '<a href="/?low=true">Low 2</a>' in page
    assert f'<a href="/?location={CELLAR}">Cellar</a>' in page
    assert "Fridge" not in page  # nothing is there
    assert '<a href="/" aria-current="true">All</a>' in page

    low = browser.get("/", params={"low": "true"}).text
    assert list(rows(low)) == ["Olive oil", "Spaghetti"]
    assert 'aria-current="true">Low 2</a>' in low

    cellar = browser.get("/", params={"location": str(CELLAR)}).text
    assert list(rows(cellar)) == ["Apple juice", "Canned tomatoes"]
    assert 'aria-current="true">Cellar</a>' in cellar

    assert browser.get("/", params={"location": str(uuid4())}).status_code == 404
    assert browser.get("/", params={"location": "x"}).status_code == 422


def test_search(browser: TestClient, db: Connection) -> None:
    create_parent(
        db, HOUSEHOLD_ID, ParentCreate(id=uuid4(), name="Müsli", default_location_id=PANTRY)
    )
    assert "Müsli" not in browser.get("/").text
    found = browser.get("/", params={"q": " MÜS "}).text
    assert text(rows(found)["Müsli"]) == "Müsli None left 0 at home"
    assert 'value="MÜS"' in found
    assert "1 found for “MÜS”" in found
    # Not a pattern.
    assert rows(browser.get("/", params={"q": "%"}).text) == {}
    assert "No product has this in its name" in browser.get("/", params={"q": "%"}).text
    assert len(rows(browser.get("/", params={"q": "  "}).text)) == 11


def test_inbox_count(browser: TestClient, db: Connection) -> None:
    for expected in ("1 scanned item is waiting", "2 scanned items are waiting"):
        with transaction(db):
            db.execute(
                insert(schema.inbox).values(
                    household_id=HOUSEHOLD_ID,
                    id=uuid4(),
                    code="4000000000990",
                    scans=5,
                    user_id=USER_ID,
                    created_at=now(),
                )
            )
        assert expected in browser.get("/").text


def test_empty_household(browser: TestClient, db: Connection) -> None:
    with transaction(db):
        for table in ("event_changes", "events", "lots", "barcodes", "product_edits", "products"):
            db.execute(delete(schema.metadata.tables[table]))
        db.execute(delete(schema.parents))
    assert "Nothing is at home yet" in browser.get("/").text
    assert "Nothing is below its minimum" in browser.get("/", params={"low": "true"}).text
    assert "Nothing has changed yet" in browser.get("/history").text


THREE = Minimum(value=3, unit=MinimumUnit.ITEMS)


def summary(count: int, missing: int, shape: PackageShape) -> ParentSummary:
    product_id = uuid4()
    return ParentSummary(
        id=uuid4(),
        name="Test",
        count=count,
        product_count=1,
        minimum=None,
        held=None,
        uncounted=0,
        started=0,
        total=None,
        is_low=False,
        default_location_id=PANTRY,
        asks_for_expiry=False,
        asks_for_weight=False,
        asks_for_amount=False,
        location_ids=[],
        next_expiry=None,
        packages=[Package(product_id=product_id, shape=shape, count=count)] if count else [],
        missing=Package(product_id=product_id, shape=shape, count=missing) if missing else None,
    )


@pytest.mark.parametrize("shape", PackageShape)
def test_drawings_fit(shape: PackageShape) -> None:
    for parent in (summary(10_000, 0, shape), summary(1, 10_000, shape)):
        drawings = presentation.shelf(parent)
        width = sum(d.width + presentation.GAP for d in drawings) - presentation.GAP
        assert 0 < width <= presentation.SHELF_WIDTH
        assert drawings[0].colour is not None


def test_drawings_exist(browser: TestClient) -> None:
    symbols = presentation.PACKAGES["shapes"].keys()
    assert symbols == {*PackageShape} - {"box"} | {"tall-box", "flat-box"}
    address = pages.static_file("packages.svg")
    defined = {*re.findall(r'<(?:g|path) id="([a-z-]+)"', browser.get(address).text)}
    assert defined == symbols | {f"{name}-missing" for name in symbols}
    for path in ("/", f"/parents/{TOMATOES}", "/products/new"):
        used = {*re.findall(r'<use href="([^#]+)#([a-z-]+)"', browser.get(path).text)}
        assert used
        assert {file for file, _ in used} == {address}
        assert {name for _, name in used} <= defined
    assert [d.colour for d in presentation.shelf(summary(0, 2, PackageShape.TIN))] == [None, None]


# Parent products


def test_parent(browser: TestClient, db: Connection, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(presentation, "today", lambda: TODAY)
    change(db, take())
    page = browser.get(f"/parents/{TOMATOES}")
    assert page.status_code == 200
    shown = text(page.text)
    assert "Canned tomatoes Parent product of 2 products 6 at home, 2.4 kg Keep at least 4" in shown
    assert "Products of “Canned tomatoes”" in shown
    assert "New items go to Pantry" in shown
    assert "Mutti Peeled tomatoes 400 g 4 at home" in shown
    assert "1 Pantry by 14 Mar 2027 Take one out" in shown
    assert "3 Cellar by 29 Aug 2028 Take one out" in shown
    assert "Cirio Chopped tomatoes 400 g 2 at home" in shown
    assert "15 Jan 2027" not in shown  # the empty lot
    changes = shown.split("Latest changes")[1]
    assert changes.index("Used 1 Cirio Chopped tomatoes Demo") < changes.index("Put in 2 Cirio")


def test_latest_changes_are_of_this_parent_and_limited(browser: TestClient, db: Connection) -> None:
    for _ in range(6):
        add = AddRequest(
            type="add",
            id=uuid4(),
            product_id=demo_id("Bonduelle Chickpeas"),
            location_id=FREEZER,
            count=9,
        )
        change(db, add)
    assert "Put in 9" not in browser.get(f"/parents/{TOMATOES}").text
    assert browser.get(f"/parents/{demo_id('Chickpeas')}").text.count("Put in 9") == 5


def test_minimum_as_an_amount(browser: TestClient, db: Connection) -> None:
    settings = ParentUpdate(
        name="Spaghetti",
        default_location_id=PANTRY,
        minimum=Minimum(value=2500, unit=MinimumUnit.GRAM),
        asks_for_expiry=True,
    )
    update_parent(db, HOUSEHOLD_ID, demo_id("Spaghetti"), settings)
    assert "keep 2.5 kg" in text(browser.get("/").text)
    page = browser.get(f"/parents/{demo_id('Spaghetti')}").text
    assert "Keep at least 2.5 kg" in text(page)
    assert "not count" not in page
    assert len(re.findall(r'#[a-z-]+-missing"', page)) == 3  # 2 boxes of 500 g are there


def test_weights_of_items(browser: TestClient, db: Connection) -> None:
    path = f"/parents/{demo_id('Cherries')}"
    shown = text(browser.get(path).text)
    assert "4 at home, 1.88 kg" in shown
    assert "1 Pantry 500 g no date" in shown
    assert "1 Pantry 480 g no date" in shown
    assert "2 Freezer 450 g no date" in shown

    cherries = demo_id("Bag of cherries")
    add = AddRequest(type="add", id=uuid4(), product_id=cherries, location_id=PANTRY, count=1)
    change(db, add)
    settings = ParentUpdate(
        name="Cherries",
        default_location_id=PANTRY,
        minimum=Minimum(value=1000, unit=MinimumUnit.GRAM),
        asks_for_expiry=False,
    )
    update_parent(db, HOUSEHOLD_ID, demo_id("Cherries"), settings)
    shown = text(browser.get(path).text)
    assert "5 at home Keep" in shown
    assert "1 Pantry not weighed no date" in shown
    assert "1 item does not count, because the weight is not known." in shown
    assert "not weighed" not in browser.get(f"/parents/{TOMATOES}").text


def test_pieces(browser: TestClient, db: Connection) -> None:
    settings = ParentUpdate(
        name="Duck eggs",
        default_location_id=PANTRY,
        minimum=Minimum(value=12, unit=MinimumUnit.PIECES),
        asks_for_expiry=True,
    )
    update_parent(db, HOUSEHOLD_ID, demo_id("Duck eggs"), settings)
    home = text(rows(browser.get("/").text)["Duck eggs"])
    assert home == "Duck eggs Pantry, 6 pieces, keep 12 pieces 1 at home"
    page = text(browser.get(f"/parents/{demo_id('Duck eggs')}").text)
    assert "1 at home, 6 pieces Keep at least 12 pieces" in page
    assert "Coop Duck eggs 6 pieces 1 at home" in page


def test_parent_without_products(browser: TestClient, db: Connection) -> None:
    parent = ParentCreate(id=uuid4(), name="Rice", default_location_id=PANTRY, minimum=THREE)
    create_parent(db, HOUSEHOLD_ID, parent)
    page = browser.get(f"/parents/{parent.id}").text
    assert "Rice Parent product 0 at home Keep at least 3" in text(page)
    assert "no products of this kind" in page
    assert page.count('#other-missing"') == 3


# History


def test_moves_say_where_things_went(browser: TestClient, db: Connection) -> None:
    lot_id = lot_of(3, 0)
    move = MoveRequest(type="move", id=uuid4(), lot_id=lot_id, location_id=FREEZER, count=2)
    change(db, move)
    assert "Moved 2 Rauch Apple juice to Freezer" in text(browser.get("/history").text)
    change(db, UndoRequest(type="undo", id=uuid4(), event_id=move.id))
    assert "Moved 2 Rauch Apple juice back to Cellar" in text(browser.get("/history").text)


def test_new_dates_in_the_history(browser: TestClient, db: Connection) -> None:
    lot_id = lot_of(3, 0)
    before = db.execute(select(lots.c.expires_on).where(lots.c.id == lot_id)).scalar_one()
    db.rollback()
    new = SetExpiryRequest(
        type="set_expiry", id=uuid4(), lot_id=lot_id, expires_on=date(2030, 5, 1), count=2
    )
    change(db, new)
    page = text(browser.get("/history").text)
    assert "Set the date of 2 Rauch Apple juice to 1 May 2030" in page
    change(db, UndoRequest(type="undo", id=uuid4(), event_id=new.id))
    page = text(browser.get("/history").text)
    assert f"Set the date of 2 Rauch Apple juice back to {full_date(before)}" in page
    change(db, SetExpiryRequest(type="set_expiry", id=uuid4(), lot_id=lot_id, count=1))
    assert "Removed the date of 1 Rauch Apple juice" in text(browser.get("/history").text)


def test_weights_in_the_history(browser: TestClient, db: Connection) -> None:
    def latest() -> str:
        page = browser.get("/history").text
        changes = page.split('<ul class="changes">')[1]
        return text(changes.split("</li>")[0]).split(" Part of")[0]

    frozen = lot_of(11, 2)
    new = SetWeightRequest(type="set_weight", id=uuid4(), lot_id=frozen, weight=1200, count=1)
    change(db, new)
    assert latest() == "Changed the weight of 1 Bag of cherries to 1.2 kg"
    change(db, UndoRequest(type="undo", id=uuid4(), event_id=new.id))
    assert latest() == "Changed the weight of 1 Bag of cherries back to 450 g"
    use = TakeRequest(type="use", id=uuid4(), lot_id=frozen, count=2)
    change(db, use)
    assert latest() == "Used 2 Bag of cherries (450 g each)"
    change(db, UndoRequest(type="undo", id=uuid4(), event_id=use.id))
    assert latest() == "Undid a change: 2 Bag of cherries (450 g each) back in"
    change(db, CorrectRequest(type="correct", id=uuid4(), lot_id=frozen, delta=1))
    assert latest() == "Corrected Bag of cherries (450 g) by +1"
    new = SetWeightRequest(type="set_weight", id=uuid4(), lot_id=frozen, weight=300, count=2)
    change(db, new)
    assert latest() == "Changed the weight of 2 Bag of cherries to 300 g each"
    change(db, SetWeightRequest(type="set_weight", id=uuid4(), lot_id=frozen, count=1))
    assert latest() == "Removed the weight of 1 Bag of cherries"


def test_history(browser: TestClient, db: Connection) -> None:
    used = take()
    change(db, used)
    change(db, UndoRequest(type="undo", id=uuid4(), event_id=used.id))
    change(db, CorrectRequest(type="correct", id=uuid4(), lot_id=used.lot_id, delta=2))
    change(db, TakeRequest(type="discard", id=uuid4(), lot_id=used.lot_id, count=3))
    page = browser.get("/history")
    lines = [
        text(line).split(" Part of Canned tomatoes Demo,")[0]
        for line in re.findall(r"<li>(.*?)</li>", page.text, re.DOTALL)
        if "Demo" in line
    ]
    assert f'Part of <a href="/parents/{TOMATOES}">Canned tomatoes</a>' in page.text
    assert lines[:4] == [
        "Threw away 3 Cirio Chopped tomatoes",
        "Corrected Cirio Chopped tomatoes by +2",
        "Undid a change: 1 Cirio Chopped tomatoes back in",
        "Used 1 Cirio Chopped tomatoes (undone)",
    ]
    assert "Older changes" not in page.text


def test_deleted_parents_in_the_history(browser: TestClient, db: Connection) -> None:
    oil = demo_id("Olive oil")
    link = f'Part of <a href="/parents/{oil}">Olive oil</a>'
    change(db, TakeRequest(type="use", id=uuid4(), lot_id=lot_of(1, 0), count=1))
    assert link in browser.get("/history").text
    delete_product(db, HOUSEHOLD_ID, demo_id("Monini Classico"))
    page = browser.get("/history")
    assert link in page.text  # Its page is still there
    assert "Monini" not in browser.get(f"/parents/{oil}").text

    delete_parent(db, HOUSEHOLD_ID, oil)
    page = browser.get("/history")
    assert str(oil) not in page.text
    assert "Used 1 Monini Classico Part of Olive oil Demo," in text(page.text)
    assert browser.get(f"/parents/{oil}").status_code == 404
    for path in ("/", "/?q=oil", "/?low=true"):
        assert "Olive oil" not in browser.get(path).text


def test_history_paging(browser: TestClient, db: Connection) -> None:
    for number in range(1, 101):
        add = AddRequest(
            type="add", id=uuid4(), product_id=MUTTI, location_id=PANTRY, count=100 + number
        )
        change(db, add)
    seen: list[str] = []
    path = "/history"
    for _ in range(3):
        page = browser.get(path).text
        assert ("Newest changes" in page) == (path != "/history")
        seen += re.findall(r"Put in (\d+)", page)
        older = re.search(r'href="(/history\?before=[^"]*)"', page)
        path = older[1] if older else ""
    assert path == ""
    assert seen[:100] == [str(100 + number) for number in range(100, 0, -1)]
    assert len(seen) == 116
    assert browser.get("/history", params={"before": str(uuid4())}).status_code == 404


# Sessions, errors and safety


@pytest.mark.parametrize("path", ["/", f"/parents/{TOMATOES}", "/history", "/settings"])
def test_pages_need_a_session(
    app: FastAPI, browser: TestClient, db: Connection, client: TestClient, path: str
) -> None:
    with TestClient(app, follow_redirects=False) as stranger:
        response = stranger.get(path)
        assert (response.status_code, response.headers["location"]) == (303, "/login")
        assert response.headers["cache-control"] == "no-store"
    # The token of the app is no web session.
    response = client.get(path, follow_redirects=False)
    assert (response.status_code, response.headers["location"]) == (303, "/login")
    with transaction(db):
        db.execute(update(schema.sessions).values(expires_at=now()))
    assert browser.get(path).headers["location"] == "/login"


def test_errors_are_pages(browser: TestClient) -> None:
    for path in ("/nothing", f"/parents/{uuid4()}", "/parents/x", "/static/nothing"):
        response = browser.get(path)
        assert response.status_code == 404
        assert response.headers["content-type"].startswith("text/html")
        assert "does not exist" in response.text
        assert 'href="/"' in response.text
    cross_site = browser.post("/logout", headers={"Origin": "https://evil.example"})
    assert cross_site.status_code == 403
    assert "sent by another site" in cross_site.text
    assert browser.put("/history").headers["allow"] == "GET"


def test_api_errors_stay_json(browser: TestClient, client: TestClient) -> None:
    assert browser.get("/api/v1/stock").json()["error"]["code"] == "not_signed_in"
    assert client.get(f"/api/v1/parents/{uuid4()}").json()["error"]["code"] == "not_found"
    assert client.get("/api/v1/parents/x").json()["error"]["code"] == "invalid_request"
    assert client.get("/api/v1/nothing").json()["error"]["code"] == "not_found"


def test_unexpected_errors(
    app: FastAPI, browser: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    def fail(*_: object) -> None:
        raise RuntimeError("secret detail")

    monkeypatch.setattr("tinkeeper.stock.get_stock", fail)
    with TestClient(app, raise_server_exceptions=False, cookies=browser.cookies) as client:
        response = client.get("/")
    assert response.status_code == 500
    assert "Something went wrong" in response.text
    assert "secret detail" not in response.text


def test_names_are_escaped(browser: TestClient, db: Connection) -> None:
    name = "<script>alert('\"&"
    escaped = "&lt;script&gt;alert(&#39;&#34;&amp;"
    with transaction(db):
        db.execute(update(schema.parents).where(schema.parents.c.id == TOMATOES).values(name=name))
        db.execute(
            update(schema.locations).where(schema.locations.c.id == PANTRY).values(name=name)
        )
        db.execute(update(schema.users).values(name=name))
        db.execute(
            update(schema.product_edits)
            .where(
                schema.product_edits.c.product_id == MUTTI, schema.product_edits.c.field == "name"
            )
            .values(value=name)
        )
    for path in ("/", f"/?location={PANTRY}", f"/parents/{TOMATOES}", "/history"):
        page = browser.get(path).text
        assert scripts(page) == ["app.js"]
        assert page.count(escaped) >= 3
    page = browser.get("/", params={"q": name}).text
    assert scripts(page) == ["app.js"]
    assert f'value="{escaped}"' in page


def test_policy_allows_all_that_pages_use(browser: TestClient) -> None:
    for path in ("/", f"/parents/{TOMATOES}", "/history", "/nothing"):
        response = browser.get(path)
        policy = response.headers["content-security-policy"]
        assert "default-src 'none'" in policy
        assert "unsafe" not in policy
        assert " style=" not in response.text
        assert scripts(response.text) == ([] if path == "/nothing" else ["app.js"])
        assert "<style" not in response.text


# On phones


def test_tabs_and_the_way_back(browser: TestClient) -> None:
    def current(page: str) -> list[str]:
        tabs = page.split('<nav class="tabs phone"')[1]
        assert 'class="scan" href="/scan"' in tabs
        return re.findall(r'<a href="([^"]*)" aria-current="page">', tabs)

    for path in ("/", "/history", "/settings"):
        page = browser.get(path).text
        assert current(page) == [path]
        assert 'class="round back"' not in page
        assert "data-refreshes" in page
    lot = f"/lots/{lot_of(5, 0)}"
    parent = f"/parents/{browser.get(lot).text.split('href="/parents/')[1][:36]}"
    for path, above in (
        (f"/parents/{TOMATOES}", "/"),
        (lot, parent),
        (f"/parents/{TOMATOES}/edit", f"/parents/{TOMATOES}"),
        (f"/products/{MUTTI}/edit", f"/parents/{TOMATOES}"),
        (f"/products/{MUTTI}/add", f"/parents/{TOMATOES}"),
        ("/products", "/settings"),
        ("/account", "/settings"),
        ("/inbox", "/"),
        ("/scan", "/"),
        ("/put-in", "/"),
        ("/products/new", "/put-in"),
        (f"/products/new?parent={TOMATOES}", f"/parents/{TOMATOES}"),
    ):
        page = browser.get(path).text
        assert f'<a class="round back" href="{above}">' in page, path
        assert 'class="tabs' not in page
    # Loading the answer to a form again would send it again.
    wrong = browser.post("/settings/locations", data={"name": " "}, headers=SAME_SITE)
    assert current(wrong.text) == ["/settings"]
    assert "data-refreshes" not in wrong.text


def test_taking_out_asks_only_if_there_is_a_choice(browser: TestClient, db: Connection) -> None:
    def buttons() -> str:
        page = browser.get(f"/parents/{TOMATOES}").text
        return page.split('<div class="main-actions phone">')[1].split("<footer")[0]

    lots_left = list(
        db.execute(
            select(lots.c.id, lots.c.count)
            .join(schema.products)
            .where(schema.products.c.parent_id == TOMATOES)
        )
    )
    db.rollback()
    assert len(lots_left) > 1
    sheet = buttons()
    assert "choose which one" in sheet and "What do you put in?" in sheet
    assert {UUID(found) for found in re.findall(r'action="/lots/([^"]*)"', sheet)} == {
        lot_id for lot_id, _ in lots_left
    }
    for lot_id, count in lots_left[1:]:
        change(db, TakeRequest(type="use", id=uuid4(), lot_id=lot_id, count=count))
    last, count = lots_left[0]
    assert re.findall(r'action="/lots/([^"]*)"', buttons()) == [str(last)]
    assert "choose which one" not in buttons()
    change(db, TakeRequest(type="use", id=uuid4(), lot_id=last, count=count))
    assert "none at home" in buttons() and "/lots/" not in buttons()


def test_no_connection(
    browser: TestClient, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    """What browsers keep for it is the same for everyone, and is there."""
    page = browser.get("/offline").text
    assert "No connection" in page
    assert "Ada" not in page and "Demo" not in page and "/logout" not in page
    worker = browser.get("/service-worker.js")
    assert worker.headers["content-type"].startswith("text/javascript")
    assert worker.headers["cache-control"] == "no-cache"
    listed = re.search(r"const FILES = (.*);", worker.text)
    assert listed
    files = json.loads(listed[1])
    assert files == re.findall(r'"(/static/[^"]*)"', page)
    assert all(browser.get(file).status_code == 200 for file in files)
    assert browser.get("/service-worker.js").text == worker.text
    # A change has to reach those who have it already.
    shutil.copytree(pages.STATIC, tmp_path / "static")
    monkeypatch.setattr(pages, "STATIC", tmp_path / "static")
    (tmp_path / "static/phone.css").write_text("new")
    changed = browser.get("/service-worker.js").text
    names = [re.search(r'"offline-\w+"', text) for text in (worker.text, changed)]
    assert names[0] and names[1] and names[0][0] != names[1][0]


# Icons


def test_icons_equal_the_originals(app: FastAPI) -> None:
    originals = {file.name for file in BRAND.iterdir()}
    assert {file.name for file in ICONS.iterdir()} == originals == set(ICON_TYPES)
    with TestClient(app) as stranger:
        for name, media_type in ICON_TYPES.items():
            response = stranger.get(f"/{name}")
            assert response.content == (BRAND / name).read_bytes()
            assert response.headers["content-type"] == media_type
        for icon in stranger.get("/manifest.webmanifest").json()["icons"]:
            assert icon["src"] in ICON_TYPES
        login = stranger.get("/login").text
    for name in ("favicon.ico", "favicon.svg", "apple-touch-icon.png", "manifest.webmanifest"):
        assert f'href="/{name}"' in login


def test_static_files(app: FastAPI, browser: TestClient) -> None:
    """Sent once and compressed. The pages are not: see `static_files`."""
    packed = {"Accept-Encoding": "gzip"}
    address = pages.static_file("packages.svg")
    first = browser.get(address, headers=packed)
    assert first.headers["content-encoding"] == "gzip"
    assert first.headers["vary"] == "Accept-Encoding"
    assert "immutable" in first.headers["cache-control"]
    assert first.content == (pages.STATIC / "packages.svg").read_bytes()
    # Without the version it could be an old one.
    assert "cache-control" not in browser.get("/static/packages.svg").headers
    assert browser.get("/static/nothing.svg?v=1").status_code == 404
    for path in ("/", "/put-in?q=tomato"):
        assert "content-encoding" not in browser.get(path, headers=packed).headers


@pytest.mark.parametrize(
    ("value", "unit", "expected"),
    [
        (400, SizeUnit.GRAM, "400 g"),
        (1000, SizeUnit.MILLILITRE, "1 l"),
        (1500, SizeUnit.GRAM, "1.5 kg"),
        (37.5, SizeUnit.GRAM, "37.5 g"),
        (100_000, SizeUnit.GRAM, "100 kg"),
        (1, SizeUnit.PIECES, "1 piece"),
        (12_000, SizeUnit.PIECES, "12000 pieces"),
    ],
)
def test_size(value: float, unit: SizeUnit, expected: str) -> None:
    assert presentation.size(Size(value=value, unit=unit)) == expected


def test_drawings_are_up_to_date() -> None:
    """Otherwise run `just drawings`."""
    number = re.compile(r"-?\d+(?:\.\d+)?")

    def numbers(text: str) -> list[float]:
        return [float(found) for found in number.findall(text)]

    script = runpy.run_path(str(REPOSITORY / "brand/packages.py"))
    for file, text in script["outputs"]().items():
        written = file.read_text("utf-8")
        assert number.sub("0", written) == number.sub("0", text), file.name
        # The last digit differs between systems, which calculate arcs a little differently.
        assert numbers(written) == pytest.approx(numbers(text), rel=0, abs=0.011), file.name


@pytest.mark.parametrize(
    ("product_id", "tin", "box", "multipack"),
    [
        (
            "00000000-0000-0000-0000-000000000000",
            ("tin", "amber"),
            ("flat-box", "forest"),
            ("multipack", "multipack-vanilla"),
        ),
        (
            "6f1c2a9e-3b47-4d58-8e21-9a0b7c5d4e3f",
            ("tin", "amber"),
            ("tall-box", "ochre"),
            ("multipack", "multipack-peach"),
        ),
        (
            "c0a8f1d2-77e4-4b1a-9c3d-5e6f708192a3",
            ("tin", "teal"),
            ("tall-box", "pasta"),
            ("multipack", "multipack-strawberry"),
        ),
    ],
)
def test_products_look_the_same_as_in_the_app(
    product_id: str, tin: tuple[str, str], box: tuple[str, str], multipack: tuple[str, str]
) -> None:
    """The same products as in the app's `PackageArtTests`."""
    for shape, expected in (
        (PackageShape.TIN, tin),
        (PackageShape.BOX, box),
        (PackageShape.MULTIPACK, multipack),
    ):
        drawing = presentation.draw(Package(product_id=UUID(product_id), shape=shape, count=1))
        assert (drawing.symbol, drawing.colour) == expected


def test_chosen_look_is_drawn() -> None:
    # Its id alone would make it a tall box.
    package = Package(
        product_id=UUID("c0a8f1d2-77e4-4b1a-9c3d-5e6f708192a3"),
        shape=PackageShape.BOX,
        look=PackageLook(drawing="flat-box", palette="ice"),
        count=1,
    )
    drawing = presentation.draw(package)
    assert (drawing.symbol, drawing.colour) == ("flat-box", "ice")
    missing = summary(0, 1, PackageShape.BOX).model_copy(update={"missing": package})
    assert [(d.symbol, d.colour) for d in presentation.shelf(missing)] == [("flat-box", None)]

    # An unknown or non-fitting look falls back to automatic selection.
    unknown = Package(
        product_id=UUID("00000000-0000-0000-0000-000000000000"),
        shape=PackageShape.BOX,
        look=PackageLook(drawing="unknown", palette="ice"),
        count=1,
    )
    fallback = presentation.draw(unknown)
    assert (fallback.symbol, fallback.colour) == ("flat-box", "forest")
    missing_unknown = summary(0, 1, PackageShape.BOX).model_copy(update={"missing": unknown})
    assert [(d.symbol, d.colour) for d in presentation.shelf(missing_unknown)] == [
        ("flat-box", None)
    ]


def test_shapes_are_called_as_in_the_app() -> None:
    texts = json.loads(
        (REPOSITORY / "ios/Tinkeeper/Sources/Texts/Localizable.xcstrings").read_text("utf-8")
    )["strings"]
    for shape in PackageShape:
        english = texts[f"shape_{shape}"]["localizations"]["en"]["stringUnit"]["value"]
        assert presentation.shape_name(shape) == english


def test_changed_files_get_another_address(
    browser: TestClient, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    """Browsers keep them without asking, which showed new pages in the old style."""

    def addresses() -> list[str]:
        return re.findall(r'(?:href|src)="(/static/[^"]+)"', browser.get("/account").text)

    before = addresses()
    names = [address.partition("?v=")[0] for address in before]
    assert names == [
        "/static/style.css",
        "/static/phone.css",
        "/static/packages.css",
        "/static/app.js",
        "/static/tinkeeper.js",
    ]
    assert all(browser.get(address).status_code == 200 for address in before)
    assert addresses() == before

    shutil.copytree(pages.STATIC, tmp_path / "static")
    monkeypatch.setattr(pages, "STATIC", tmp_path / "static")
    (tmp_path / "static/packages.css").write_text("new")
    changed = {old for old, new in zip(before, addresses(), strict=True) if old != new}
    assert changed == {before[2]}

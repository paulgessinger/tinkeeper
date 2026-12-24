"""Changing the stock on the web pages, which everyone in the household can do."""

import re
from collections.abc import Generator
from uuid import UUID, uuid4

import pytest
from conftest import lot_of
from fastapi import FastAPI
from fastapi.testclient import TestClient
from httpx2 import Response
from sqlalchemy import Connection, func, select
from test_web import text

from tinkeeper import schema
from tinkeeper.demo import CELLAR, FREEZER, HOUSEHOLD_ID, PANTRY, demo_id
from tinkeeper.models import ProductField, ProductInfo, Size, SizeUnit
from tinkeeper.products import delete_product
from tinkeeper.routes.forms import ParentDraft, ProductDraft

SAME_SITE = {"Origin": "http://testserver"}
TOMATOES, CHERRIES = demo_id("Canned tomatoes"), demo_id("Cherries")
MUTTI = demo_id("Mutti Peeled tomatoes")
JUICE = lot_of(3, 0)
FROZEN = lot_of(11, 2)
FORMS: list[tuple[str, dict[str, str]]] = [
    (f"/products/{MUTTI}/add", {"location_id": str(PANTRY), "count": "1"}),
    (f"/lots/{JUICE}", {"type": "use", "count": "1"}),
    (f"/events/{demo_id('event 3 0')}/undo", {}),
]


@pytest.fixture
def browser(app: FastAPI, db: Connection) -> Generator[TestClient]:
    """Signed in as a regular user."""
    with TestClient(app, headers=SAME_SITE, follow_redirects=False) as client:
        client.post("/login", data={"name": "Ada", "household": "Demo"})
        yield client


def send(client: TestClient, path: str, **values: str) -> Response:
    return client.post(path, data={"id": str(uuid4())} | values)


def follow(client: TestClient, response: Response) -> str:
    assert response.status_code == 303, text(response.text)
    return client.get(response.headers["location"]).text


def count(db: Connection, lot_id: UUID) -> int:
    db.rollback()
    return db.execute(select(schema.lots.c.count).where(schema.lots.c.id == lot_id)).scalar_one()


def number_of_events(db: Connection) -> int:
    db.rollback()
    return db.execute(select(func.count()).select_from(schema.events)).scalar_one()


@pytest.mark.parametrize(("path", "values"), FORMS)
def test_who_can_send_forms(
    app: FastAPI, browser: TestClient, db: Connection, path: str, values: dict[str, str]
) -> None:
    before = number_of_events(db)
    form = {"id": str(uuid4())} | values
    with TestClient(app, headers=SAME_SITE, follow_redirects=False) as stranger:
        assert stranger.post(path, data=form).headers["location"] == "/login"
    for headers in ({"Origin": "https://evil.example"}, {"Sec-Fetch-Site": "cross-site"}):
        assert browser.post(path, data=form, headers=headers).status_code == 403
    assert number_of_events(db) == before
    assert browser.post(path, data=form).status_code == 303
    # Sending it again, for example with a second click, has no further effect.
    assert browser.post(path, data=form).status_code == 303
    assert number_of_events(db) == before + 1


def test_put_in(browser: TestClient, db: Connection) -> None:
    path = f"/products/{MUTTI}/add"
    page = browser.get(path).text
    assert f'<option value="{PANTRY}" selected>' in page
    assert 'name="expires_on"' in page and 'name="weight"' not in page
    added = send(browser, path, location_id=str(FREEZER), count="3", expires_on="2027-05-01")
    page = text(follow(browser, added))
    assert page.index("Put in 3 Mutti Peeled tomatoes Undo") < page.index("Parent product of")
    assert "3 Freezer by 1 May 2027" in page

    page = browser.get(f"/products/{demo_id('Bag of cherries')}/add").text
    assert 'name="weight"' in page
    added = send(
        browser,
        f"/products/{demo_id('Bag of cherries')}/add",
        location_id=str(PANTRY),
        count="1",
        weight="520",
    )
    assert "1 Pantry 520 g no date" in text(follow(browser, added))


@pytest.mark.parametrize(
    ("wrong", "message"),
    [
        ({"count": "0"}, "Enter how many"),
        ({"count": ""}, "Enter how many"),
        ({"count": "1.5"}, "Enter how many"),
        ({"expires_on": "tomorrow"}, "Enter the expiry date"),
        ({"weight": "-5"}, "Enter the weight"),
        ({"location_id": ""}, "Choose a location."),
    ],
)
def test_mistakes_keep_what_was_typed(
    browser: TestClient, db: Connection, wrong: dict[str, str], message: str
) -> None:
    before = number_of_events(db)
    values = {"location_id": str(FREEZER), "count": "7", "expires_on": "2027-05-01"} | wrong
    answer = send(browser, f"/products/{MUTTI}/add", **values)
    assert answer.status_code == 422
    assert message in answer.text
    if "expires_on" not in wrong:
        assert 'value="2027-05-01"' in answer.text
    if "count" not in wrong:
        assert 'value="7"' in answer.text
    if "location_id" not in wrong:
        assert f'<option value="{FREEZER}" selected>' in answer.text
    assert number_of_events(db) == before


def test_change_items(browser: TestClient, db: Connection) -> None:
    path = f"/lots/{JUICE}"
    there = count(db, JUICE)
    page = text(browser.get(path).text)
    assert f"How many of {there}" in page
    assert "Weight" not in page

    def change(kind: str, how_many: str = "1", **values: str) -> str:
        return text(follow(browser, send(browser, path, type=kind, count=how_many, **values)))

    assert "Used 1 Rauch Apple juice Undo" in change("use")
    assert "Threw away 1 Rauch Apple juice" in change("discard")
    assert "Moved 1 Rauch Apple juice to Freezer" in change("move", location_id=str(FREEZER))
    dated = change("set_expiry", expires_on="2030-05-01")
    assert "Set the date of 1 Rauch Apple juice to 1 May 2030" in dated
    assert count(db, JUICE) == there - 4
    corrected = change("correct", "20", seen=str(there - 4))
    assert f"Corrected Rauch Apple juice by +{20 - (there - 4)}" in corrected
    assert count(db, JUICE) == 20
    # Somebody took one out while the page was open. Both changes count.
    change("use")
    change("correct", "18", seen="20")
    assert count(db, JUICE) == 17
    change("correct", "0", seen="17")
    assert count(db, JUICE) == 0


def test_change_weight(browser: TestClient, db: Connection) -> None:
    path = f"/lots/{FROZEN}"
    assert 'name="weight" value="450"' in browser.get(path).text
    changed = send(browser, path, type="set_weight", count="1", weight="400")
    assert "Changed the weight of 1 Bag of cherries to 400 g" in text(follow(browser, changed))
    changed = send(browser, path, type="set_weight", count="1")
    assert "Removed the weight of 1 Bag of cherries" in text(follow(browser, changed))


def test_items_that_are_gone(browser: TestClient, db: Connection) -> None:
    path = f"/lots/{JUICE}"
    there = count(db, JUICE)
    refused = send(browser, path, type="use", count=str(there + 1))
    assert refused.status_code == 409
    assert "There are not that many left" in refused.text
    assert f'name="count" value="{there + 1}"' in refused.text
    send(browser, path, type="use", count=str(there))
    refused = send(browser, path, type="use", count="1")
    assert refused.status_code == 409
    assert "There is nothing left of this item." in refused.text
    assert "Apple juice" in refused.text
    # Also if the page is opened again
    assert "There is nothing left of this item." in browser.get(path).text


def test_refused_discard_keeps_the_number(browser: TestClient, db: Connection) -> None:
    there = count(db, JUICE)
    refused = send(browser, f"/lots/{JUICE}", type="discard", count=str(there + 5))
    assert f'id="count-use" name="count" value="{there + 5}"' in refused.text


def test_correct_a_large_number(browser: TestClient, db: Connection) -> None:
    path = f"/lots/{JUICE}"
    for _ in range(2):
        there = count(db, JUICE)
        send(browser, path, type="correct", count=str(there + 9_000), seen=str(there))
    there = count(db, JUICE)
    assert there > 18_000
    refused = send(browser, path, type="correct", count="5", seen=str(there))
    assert refused.status_code == 422 and "by up to 10000 at a time" in refused.text
    send(browser, path, type="correct", count=str(there - 1), seen=str(there))
    assert count(db, JUICE) == there - 1


def test_no_undo_for_deleted_products(browser: TestClient, db: Connection) -> None:
    there = count(db, JUICE)
    assert f"/events/{demo_id('event 3 0')}/undo" in browser.get("/history").text
    send(browser, f"/lots/{JUICE}", type="use", count=str(there))
    delete_product(db, HOUSEHOLD_ID, demo_id("Rauch Apple juice"))
    page = browser.get("/history").text
    assert "Put in 6 Rauch Apple juice" in text(page)
    assert f"/events/{demo_id('event 3 0')}/undo" not in page


def test_form_sent_before(browser: TestClient, db: Connection) -> None:
    """The browser can go back to a form and send it with something else in it."""
    path, form = f"/lots/{JUICE}", {"id": str(uuid4()), "type": "use"}
    assert browser.post(path, data=form | {"count": "1"}).status_code == 303
    there = count(db, JUICE)
    refused = browser.post(path, data=form | {"count": "2"})
    assert refused.status_code == 409
    assert "This form was sent before" in refused.text
    assert form["id"] not in refused.text
    assert count(db, JUICE) == there


def test_undo(browser: TestClient, db: Connection) -> None:
    there = count(db, JUICE)
    page = follow(browser, send(browser, f"/lots/{JUICE}", type="use", count="1"))
    undo = re.findall(r'action="(/events/[^"]*/undo)"', page)[0]
    page = follow(browser, send(browser, undo))
    assert count(db, JUICE) == there
    assert "Undid a change: 1 Rauch Apple juice back in" in text(page)
    assert undo not in page

    again = send(browser, undo)
    assert again.status_code == 409
    assert "This was undone already" in again.text
    again = send(browser, undo, from_history="true")
    assert "This was undone already" in again.text and "<h1>History</h1>" in again.text


def test_undo_in_the_history(browser: TestClient, db: Connection) -> None:
    send(browser, f"/lots/{JUICE}", type="use", count="1")
    page = browser.get("/history").text
    assert 'name="from_history"' in page
    undo = re.findall(r'action="(/events/[^"]*/undo)"', page)[0]
    undone = send(browser, undo, from_history="true")
    assert undone.headers["location"].startswith("/history?changed=")
    assert "back in" in text(follow(browser, undone))
    # Nobody can make the page say something that did not happen.
    assert 'role="status"' not in browser.get(f"/history?changed={uuid4()}").text


# What was typed


def test_only_changed_fields_are_sent() -> None:
    known = ProductInfo(name="Peeled", brand="Mutti", size=Size(value=1500, unit=SizeUnit.GRAM))
    draft = ProductDraft.of(known)
    assert (draft.size, draft.size_unit) == ("1.5", "kg")
    seen = ProductDraft.of(known)
    changes = draft.changes(seen)
    assert (changes.edits, changes.clear, changes.reset) == (ProductInfo(), [], [])

    draft = draft.model_copy(update={"name": " Whole ", "brand": "", "size": "2,5"})
    changes = draft.changes(seen)
    assert changes.edits == ProductInfo(name="Whole", size=Size(value=2500, unit=SizeUnit.GRAM))
    assert changes.clear == [ProductField.BRAND]

    # The same size, written differently
    same = seen.model_copy(update={"size": "1500.0", "size_unit": "g"})
    assert same.changes(seen).edits == ProductInfo()

    # Typed as the source has it, so it follows the source again.
    mine = known.model_copy(update={"name": "Mine"})
    changes = ProductDraft.of(known).changes(ProductDraft.of(mine), known, [ProductField.NAME])
    assert (changes.edits, changes.reset) == (ProductInfo(), [ProductField.NAME])


@pytest.mark.parametrize(
    ("minimum", "unit", "expected"),
    [
        ("", "items", None),
        ("4", "items", (4, "items")),
        ("2.5", "kg", (2500, "g")),
        ("1.005", "kg", (1005, "g")),
        ("12", "pieces", (12, "pieces")),
    ],
)
def test_minimum(minimum: str, unit: str, expected: tuple[float, str] | None) -> None:
    draft = ParentDraft(
        parent_name="Rice", default_location_id=str(CELLAR), minimum=minimum, minimum_unit=unit
    )
    stored = draft.update().minimum
    assert (stored and (stored.value, stored.unit.value)) == expected

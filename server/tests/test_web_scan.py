"""The page for scanning, as its script uses it: each form gets its rows as the answer."""

import re
import shutil
from html import unescape
from pathlib import Path
from typing import Any
from uuid import UUID, uuid4, uuid5

import httpx2
import pytest
from conftest import lot_of, scripts
from fastapi import FastAPI
from fastapi.testclient import TestClient
from sqlalchemy import Connection, func, select, update
from test_lookup import NUTELLA, UNKNOWN, Upstream
from test_web import text
from test_web_changes import MUTTI, SAME_SITE, browser, count, number_of_events
from test_web_inbox import DEMO, MUTTI_CODE, SHOP_ONLY

from tinkeeper import kept, openfoodfacts, products, schema, stock
from tinkeeper.db import transaction
from tinkeeper.demo import HOUSEHOLD_ID, demo_id
from tinkeeper.models import TakeRequest
from tinkeeper.routes import pages
from tinkeeper.routes import scan as scan_routes

__all__ = ["browser"]

SPAGHETTI_CODE = "4000000000020"
SPAGHETTI, SPAGHETTI_LOT = demo_id("Barilla No. 5"), lot_of(2, 0)
CHICKPEAS_LOT = lot_of(6, 0)
SOON, LATER = lot_of(4, 0), lot_of(4, 1)


@pytest.fixture(autouse=True)
def upstream(monkeypatch: pytest.MonkeyPatch) -> Upstream:
    upstream = Upstream()
    client = openfoodfacts.Client(httpx2.MockTransport(upstream))
    monkeypatch.setattr(openfoodfacts, "client", client)
    return upstream


def post(client: TestClient, path: str, status: int = 200, **values: object) -> list[str]:
    """The rows, newest first."""
    data = {"only_rows": "true"} | {name: str(value) for name, value in values.items()}
    response = client.post(path, data=data)
    assert response.status_code == status, text(response.text)
    assert "<html" not in response.text
    return re.findall(r"<li data-row.*?</li>", response.text, re.DOTALL)


def scan(client: TestClient, code: str, mode: str, scan_id: UUID, **values: Any) -> str:
    (row,) = post(client, "/scan", id=scan_id, code=code, mode=mode, **values)
    assert f'data-row="{scan_id}"' in row
    return row


def says(row: str) -> str:
    found = re.search(r'data-says="([^"]*)"', row)
    assert found
    return unescape(found[1])


def buttons(row: str) -> list[str]:
    return [text(button) for button in re.findall(r"<button.*?</button>", row, re.DOTALL)]


def waiting(db: Connection) -> list[tuple[UUID, str]]:
    db.rollback()
    return [(item.id, item.code) for item in stock.list_inbox(db, HOUSEHOLD_ID)]


def test_ask(browser: TestClient, db: Connection) -> None:
    before = number_of_events(db)
    scan_id = uuid4()
    row = scan(browser, SPAGHETTI_CODE, "ask", scan_id)
    assert "Barilla No. 5 2 at home" in text(row)
    assert buttons(row) == ["Put in", "Take out"]
    assert "data-open" in row
    row = scan(browser, UNKNOWN, "ask", uuid4())
    assert f"New product New, barcode {UNKNOWN}" in text(row)
    assert buttons(row) == ["Put in", "Take out"]
    assert number_of_events(db) == before
    assert not waiting(db)
    # The answer has the same id.
    row = scan(browser, SPAGHETTI_CODE, "take_out", scan_id)
    assert "Taken out 1, now 1 at home" in text(row)
    assert "data-open" not in row


def test_put_in(browser: TestClient, db: Connection) -> None:
    before = number_of_events(db)
    scan_id = uuid4()
    for _ in range(2):  # As if the first answer did not arrive
        row = scan(browser, SPAGHETTI_CODE, "put_in", scan_id)
        assert "Put in 1, now 3 at home. Usually kept in Pantry" in text(row)
        assert says(row) == "+1 Barilla No. 5"
        assert buttons(row) == ["Undo Barilla No. 5"]
    assert count(db, SPAGHETTI_LOT) == 3
    assert number_of_events(db) == before + 1


def test_unknown_products_wait(browser: TestClient, db: Connection) -> None:
    scan_id = uuid4()
    for _ in range(2):
        row = scan(browser, UNKNOWN, "put_in", scan_id)
        assert "New, waits to be sorted out" in text(row)
        assert f'href="/inbox/{scan_id}"' in row
    assert waiting(db) == [(scan_id, UNKNOWN)]
    assert "Nutella" in text(scan(browser, NUTELLA, "put_in", uuid4()))
    before = number_of_events(db)
    row = scan(browser, UNKNOWN, "take_out", uuid4())
    assert "nothing was taken out" in text(row)
    assert "data-problem" in row
    assert number_of_events(db) == before
    for _ in range(2):
        (row,) = post(browser, f"/scan/{scan_id}/undo")
        assert "not waiting any more" in text(row)
        assert buttons(row) == []
    assert [code for _, code in waiting(db)] == [NUTELLA]


def test_take_out(browser: TestClient, db: Connection) -> None:
    scan_id = uuid4()
    for _ in range(2):
        row = scan(browser, SPAGHETTI_CODE, "take_out", scan_id)
        assert "Taken out 1, now 1 at home" in text(row)
        assert says(row) == "−1 Barilla No. 5"
    scan(browser, SPAGHETTI_CODE, "take_out", uuid4())
    row = scan(browser, SPAGHETTI_CODE, "take_out", uuid4())
    assert "Not in stock, nothing was changed" in text(row)
    assert count(db, SPAGHETTI_LOT) == 0


def test_which_one(browser: TestClient, db: Connection) -> None:
    """The design says to ask, and not to take what expires first."""
    before, scan_id = number_of_events(db), uuid4()
    row = scan(browser, MUTTI_CODE, "take_out", scan_id)
    assert "Which one do you take out?" in text(row)
    assert re.findall(r'name="lot_id" value="([^"]*)"', row) == [str(SOON), str(LATER)]
    assert "Pantry (1)" in buttons(row)[0]
    assert "Cellar (3)" in buttons(row)[1]
    assert number_of_events(db) == before
    for _ in range(2):
        row = scan(browser, MUTTI_CODE, "take_out", scan_id, lot_id=LATER, count=1)
        assert "Taken out 1, now 3 at home" in text(row)
    assert (count(db, SOON), count(db, LATER)) == (1, 2)


def test_the_chosen_one_is_gone(browser: TestClient, db: Connection) -> None:
    scan(browser, MUTTI_CODE, "take_out", uuid4(), lot_id=SOON, count=1)
    row = scan(browser, MUTTI_CODE, "take_out", uuid4(), lot_id=SOON, count=1)
    assert "There is nothing left of that one." in text(row)
    assert "data-open" in row
    assert str(SOON) not in row
    # One of another product is not there at all.
    values = {"code": MUTTI_CODE, "mode": "take_out", "lot_id": str(CHICKPEAS_LOT)}
    response = browser.post("/scan", data={"id": str(uuid4()), "only_rows": "true"} | values)
    assert response.status_code == 404


def test_somebody_was_faster(
    browser: TestClient, db: Connection, monkeypatch: pytest.MonkeyPatch
) -> None:
    look_up = products.look_up

    def slow(*args: Any) -> Any:
        found = look_up(*args)
        db.rollback()
        both = TakeRequest(type="use", id=uuid4(), lot_id=SPAGHETTI_LOT, count=2)
        stock.record_event(db, HOUSEHOLD_ID, DEMO, both)
        return found

    monkeypatch.setattr(products, "look_up", slow)
    before = number_of_events(db)
    row = scan(browser, SPAGHETTI_CODE, "take_out", uuid4())
    assert "Somebody else has just taken some" in text(row)
    assert number_of_events(db) == before + 1


def test_more_than_one_item_for_each_barcode(browser: TestClient, db: Connection) -> None:
    """If the item that is chosen has fewer, the rest is asked for."""
    with transaction(db):
        db.execute(
            update(schema.barcodes)
            .where(schema.in_household(schema.barcodes, HOUSEHOLD_ID))
            .where(schema.barcodes.c.code == MUTTI_CODE)
            .values(items_per_scan=3)
        )
    kept.clear()
    scan_id = uuid4()
    assert "Which one? 3 to take out" in text(scan(browser, MUTTI_CODE, "take_out", scan_id))
    values: dict[str, Any] = {
        "id": scan_id,
        "code": MUTTI_CODE,
        "mode": "take_out",
        "count": 3,
        "lot_id": SOON,
    }
    for _ in range(2):
        # There is only one lot left, so nobody has to choose.
        rest, taken = post(browser, "/scan", **values)
        assert "Taken out 1, now" in text(taken)
        assert "Taken out 2, now 1 at home" in text(rest)
        assert f'data-row="{uuid5(scan_id, "rest")}"' in rest
    assert (count(db, SOON), count(db, LATER)) == (0, 1)
    values |= {"id": uuid4(), "lot_id": LATER}
    missing, taken = post(browser, "/scan", **values)
    assert "Taken out 1, now 0 at home" in text(taken)
    assert "2 not in stock" in text(missing)
    row = scan(browser, MUTTI_CODE, "put_in", uuid4())
    assert "Put in 3, now 3 at home" in text(row)


def test_undo(browser: TestClient, db: Connection) -> None:
    before, scan_id = number_of_events(db), uuid4()
    scan(browser, SPAGHETTI_CODE, "take_out", scan_id)
    for _ in range(2):
        (row,) = post(browser, f"/scan/{scan_id}/undo")
        assert says(row) == "Undone: Barilla No. 5"
        assert buttons(row) == []
    assert count(db, SPAGHETTI_LOT) == 2
    assert number_of_events(db) == before + 2

    scan(browser, SPAGHETTI_CODE, "put_in", scan_id := uuid4())
    for _ in range(3):
        scan(browser, SPAGHETTI_CODE, "take_out", uuid4())
    (row,) = post(browser, f"/scan/{scan_id}/undo", status=409)
    assert 'role="alert"' in row
    assert "data-problem" in row
    assert browser.post(f"/scan/{uuid4()}/undo").status_code == 404


def test_expiry_date(browser: TestClient, db: Connection) -> None:
    assert 'type="date"' not in scan(browser, SPAGHETTI_CODE, "put_in", uuid4())
    before, scan_id = number_of_events(db), uuid4()
    assert 'type="date"' in scan(browser, MUTTI_CODE, "put_in", scan_id)
    (row,) = post(browser, f"/scan/{scan_id}/expiry", status=422, expires_on="")
    assert "Enter the expiry date." in text(row)
    for _ in range(2):
        (row,) = post(browser, f"/scan/{scan_id}/expiry", expires_on="2027-05-01")
        assert "Put in 1, now 5 at home" in text(row)
        assert f'data-row="{uuid5(scan_id, "by 2027-05-01")}"' in row
    assert number_of_events(db) == before + 3
    (product,) = products.get_products(db, HOUSEHOLD_ID, [MUTTI])
    assert [lot.count for lot in product.lots if str(lot.expires_on) == "2027-05-01"] == [1]
    # The first one was undone with that.
    post(browser, f"/scan/{scan_id}/expiry", status=409, expires_on="2027-06-01")
    assert number_of_events(db) == before + 3
    # It can be corrected in the new row, and sending the same again changes nothing.
    path = f"/scan/{uuid5(scan_id, 'by 2027-05-01')}/expiry"
    (row,) = post(browser, path, expires_on="2027-05-01")
    assert number_of_events(db) == before + 3
    assert 'value="2027-05-01"' in row
    (row,) = post(browser, path, expires_on="2027-06-01")
    assert "now 5 at home, by 1 Jun 2027" in text(row)
    db.rollback()
    (product,) = products.get_products(db, HOUSEHOLD_ID, [MUTTI])
    assert not [lot for lot in product.lots if str(lot.expires_on) == "2027-05-01"]


def expiry_path(row: str) -> str | None:
    """Where the script sends the date that it has read."""
    found = re.search(r'data-expiry="([^"]*)"', row)
    return found and found[1]


def test_what_a_date_can_be_read_for(browser: TestClient) -> None:
    assert expiry_path(scan(browser, SPAGHETTI_CODE, "ask", uuid4())) is None
    assert expiry_path(scan(browser, SPAGHETTI_CODE, "take_out", uuid4())) is None
    # Also if nobody is asked for the date of this product.
    path = expiry_path(scan(browser, SPAGHETTI_CODE, "put_in", scan_id := uuid4()))
    assert path
    assert path == f"/scan/{scan_id}/expiry"
    (row,) = post(browser, path, expires_on="2027-05-01")
    assert says(row) == "+1 Barilla No. 5, by 1 May 2027"
    assert expiry_path(row) is None
    assert 'type="date"' in row
    dated = uuid5(scan_id, "by 2027-05-01")
    (row,) = post(browser, f"/scan/{dated}/undo")
    assert expiry_path(row) is None
    assert "May" not in text(row)


def test_date_of_an_unknown_product(browser: TestClient, db: Connection) -> None:
    path = expiry_path(scan(browser, UNKNOWN, "put_in", scan_id := uuid4()))
    assert path
    dated = uuid5(scan_id, "by 2027-05-01")
    for _ in range(2):
        (row,) = post(browser, path, expires_on="2027-05-01")
        assert "waits to be sorted out, by 1 May 2027" in text(row)
        assert f'href="/inbox/{dated}"' in row
        assert waiting(db) == [(dated, UNKNOWN)]
    assert str(stock.get_inbox_item(db, HOUSEHOLD_ID, dated).expires_on) == "2027-05-01"
    # The first one is not waiting any more.
    (row,) = post(browser, path, status=409, expires_on="2027-06-01")
    assert "This scan is not waiting any more." in text(row)
    assert waiting(db) == [(dated, UNKNOWN)]


def test_barcodes_that_do_not_work(browser: TestClient, db: Connection) -> None:
    before = number_of_events(db)
    for code in ("", "123", "4000000000021"):
        (row,) = post(browser, "/scan", status=422, id=uuid4(), code=code, mode="put_in")
        assert "Check the digits." in text(row)
    row = scan(browser, SHOP_ONLY, "put_in", uuid4())
    assert "This barcode only works in the shop." in text(row)
    assert number_of_events(db) == before
    assert not waiting(db)


def test_an_id_stands_for_one_scan(browser: TestClient, db: Connection) -> None:
    """After going back in the browser, the page has the id of the scan before."""
    known, unknown = uuid4(), uuid4()
    scan(browser, SPAGHETTI_CODE, "put_in", known)
    scan(browser, UNKNOWN, "put_in", unknown)
    before = number_of_events(db)
    for scan_id, code, mode in (
        (known, MUTTI_CODE, "put_in"),
        (known, SPAGHETTI_CODE, "take_out"),
        (unknown, NUTELLA, "put_in"),
        (unknown, UNKNOWN, "take_out"),
    ):
        (row,) = post(browser, "/scan", status=409, id=scan_id, code=code, mode=mode)
        assert "This form was sent before." in text(row)
    assert number_of_events(db) == before
    assert len(waiting(db)) == 1


def test_without_a_script(browser: TestClient) -> None:
    page = browser.get("/scan?mode=put_in").text
    assert 'value="put_in" autocomplete="off" checked' in page
    assert "<noscript>" in page
    form = {"id": str(uuid4()), "code": "4000 0000 00020", "mode": "put_in"}
    answer = browser.post("/scan", data=form)
    assert answer.status_code == 200
    assert "Put in 1, now 3 at home" in text(answer.text)
    assert 'value="put_in" autocomplete="off" checked' in answer.text
    new_id = re.search(r'name="id" value="([^"]*)"', answer.text)
    assert new_id and new_id[1] != form["id"]
    answer = browser.post(f"/scan/{form['id']}/undo")
    assert "Undone" in text(answer.text)


def test_only_this_page_has_a_wider_policy(browser: TestClient) -> None:
    page = browser.get("/scan")
    policy = page.headers["content-security-policy"]
    assert policy.startswith("default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; ")
    assert "connect-src 'self'; " in policy
    assert "unsafe-inline" not in policy and "'unsafe-eval'" not in policy
    assert not re.search(r"<script(?![^>]* src=)| style=| on\w+=", page.text)
    for name in ("zxing/reader.js", "zxing/zxing_reader.wasm", "zxing/LICENSES.txt", "scan.js"):
        address = pages.static_file(name)
        assert address in page.text
        assert browser.get(address).status_code == 200
    # Browsers refuse to compile it while it loads if it has another type.
    wasm = browser.get("/static/zxing/zxing_reader.wasm")
    assert wasm.headers["content-type"] == "application/wasm"
    for path in ("/", "/put-in", "/inbox", "/account", "/login"):
        policy = browser.get(path).headers["content-security-policy"]
        assert "wasm" not in policy and "connect-src" not in policy


def test_who_can_scan(app: FastAPI, browser: TestClient, db: Connection) -> None:
    before = number_of_events(db)
    form = {"id": str(uuid4()), "code": SPAGHETTI_CODE, "mode": "put_in", "only_rows": "true"}
    with TestClient(app, headers=SAME_SITE, follow_redirects=False) as stranger:
        assert stranger.get("/scan").headers["location"] == "/login"
        # The script takes a redirect as being signed out.
        assert stranger.post("/scan", data=form).status_code == 303
    evil = {"Origin": "https://evil.example"}
    scan(browser, SPAGHETTI_CODE, "put_in", scan_id := uuid4())
    for path in ("/scan", f"/scan/{scan_id}/undo", f"/scan/{scan_id}/expiry"):
        assert browser.post(path, data=form, headers=evil).status_code == 403
    assert number_of_events(db) == before + 1


def test_deleted_products(browser: TestClient, db: Connection) -> None:
    scan(browser, SPAGHETTI_CODE, "take_out", uuid4())
    scan(browser, SPAGHETTI_CODE, "take_out", scan_id := uuid4())
    products.delete_product(db, HOUSEHOLD_ID, SPAGHETTI)
    (row,) = post(browser, "/scan", id=uuid4(), code=SPAGHETTI_CODE, mode="ask")
    assert "New, barcode" in text(row)
    response = browser.post(f"/scan/{scan_id}/undo", data={"only_rows": "true"})
    assert "Undo" not in text(response.text)


def test_events_are_those_of_the_person(browser: TestClient, db: Connection) -> None:
    scan(browser, SPAGHETTI_CODE, "put_in", scan_id := uuid4())
    db.rollback()
    event = stock.find_change(db, HOUSEHOLD_ID, scan_id)
    assert event and event.user_name == "Ada"
    assert db.execute(select(func.count()).select_from(schema.inbox)).scalar_one() == 0


def test_the_date_reader_is_offered_if_it_is_there(
    browser: TestClient, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    """It is not committed, so this has other files in its place."""
    static = tmp_path / "static"
    shutil.copytree(pages.STATIC, static, ignore=shutil.ignore_patterns("dates"))
    monkeypatch.setattr(pages, "STATIC", static)
    monkeypatch.setattr(scan_routes, "STATIC", static)
    page = browser.get("/scan").text
    assert "Read dates" not in page
    assert "dates.js" not in page

    (static / "dates").mkdir()
    for name in scan_routes.DATE_READER:
        (static / "dates" / name).write_text(name)
    page = browser.get("/scan").text
    assert "Read dates" in page
    for name in ("dates.js", "dates-worker.js", *(f"dates/{it}" for it in scan_routes.DATE_READER)):
        assert pages.static_file(name) in page
    # They are only loaded when somebody wants it.
    assert "dates" not in scripts(page)


# Parts of an item

EGGS_CODE = "4000000000129"
EGGS_LOT = lot_of(12, 0)


def test_how_much(browser: TestClient, db: Connection) -> None:
    before, scan_id = number_of_events(db), uuid4()
    row = scan(browser, EGGS_CODE, "take_out", scan_id)
    assert says(row) == "Coop Duck eggs. How much?"
    assert "data-open" in row
    assert "How much do you take out?" in text(row) and "of 6 pieces" in text(row)
    assert buttons(row) == ["Take out", "Whole package"]
    assert number_of_events(db) == before
    answer = {"lot_id": EGGS_LOT, "count": 1, "unit": "pieces"}
    for amount, problem in (("some", "Enter how much"), ("7", "There is only 6 pieces left")):
        row = scan(browser, EGGS_CODE, "take_out", scan_id, amount=amount, **answer)
        assert problem in text(row)
        assert f'value="{amount}"' in row and "data-open" in row
    for _ in range(2):
        row = scan(browser, EGGS_CODE, "take_out", scan_id, amount="2", **answer)
        assert "Taken out 2 pieces, 4 pieces left in it" in text(row)
        assert says(row) == "−2 pieces, Coop Duck eggs"
        assert "data-open" not in row
    assert number_of_events(db) == before + 1
    # The next scan of the same box
    row = scan(browser, EGGS_CODE, "take_out", uuid4())
    assert "of 4 pieces" in text(row)
    assert buttons(row) == ["Take out", "All that is left"]


def test_the_whole_package(browser: TestClient, db: Connection) -> None:
    answer = {"lot_id": EGGS_LOT, "count": 1, "unit": "pieces", "amount": "1", "whole": "true"}
    row = scan(browser, EGGS_CODE, "take_out", uuid4(), **answer)
    assert "Taken out 1, now 0 at home" in text(row)
    assert count(db, EGGS_LOT) == 0


def test_a_form_that_was_sent_with_another_answer(browser: TestClient, db: Connection) -> None:
    scan_id = uuid4()
    answer: dict[str, Any] = {
        "id": scan_id,
        "code": EGGS_CODE,
        "mode": "take_out",
        "lot_id": EGGS_LOT,
        "count": 1,
        "unit": "pieces",
        "amount": "2",
    }
    post(browser, "/scan", **answer)
    before = number_of_events(db)
    for other in ({"amount": "3"}, {"amount": "2", "whole": "true"}, {"amount": "some"}):
        (row,) = post(browser, "/scan", 409, **(answer | other))
        assert "This form was sent before" in text(row)
    assert number_of_events(db) == before


def set_size(client: TestClient, size: str, unit: str) -> None:
    data = {"name": "Duck eggs", "size": size, "size_unit": unit}
    path = f"/products/{demo_id('Coop Duck eggs')}/edit"
    answer = client.post(path, data=data | {"parent": str(demo_id("Duck eggs"))})
    assert answer.status_code == 303, text(answer.text)


def test_the_size_was_changed_meanwhile(browser: TestClient, db: Connection) -> None:
    before = number_of_events(db)
    answer: dict[str, Any] = {"lot_id": EGGS_LOT, "count": 1, "unit": "pieces"}
    set_size(browser, "400", "g")
    row = scan(browser, EGGS_CODE, "take_out", uuid4(), amount="2", **answer)
    assert "Its size was changed" in text(row) and "of 400 g" in text(row)
    set_size(browser, "", "g")
    for amount in ("2", "0"):
        answer |= {"id": uuid4(), "code": EGGS_CODE, "mode": "take_out", "amount": amount}
        (row,) = post(browser, "/scan", 422, **answer)
        assert "Nobody knows any more how much is in it" in text(row)
    assert number_of_events(db) == before


def test_a_multipack_never_asks_how_much(browser: TestClient, db: Connection) -> None:
    with transaction(db):
        db.execute(
            update(schema.barcodes)
            .where(schema.in_household(schema.barcodes, HOUSEHOLD_ID))
            .where(schema.barcodes.c.code == EGGS_CODE)
            .values(items_per_scan=2)
        )
    kept.clear()
    values: dict[str, Any] = {"id": uuid4(), "code": EGGS_CODE, "mode": "take_out", "count": 1}
    (row,) = post(browser, "/scan", **values)
    assert "Taken out 1, now 0 at home" in text(row)

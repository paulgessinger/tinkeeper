"""The product files, see ``api/products.md``: making them, and filling the copy from them."""

import json
import lzma
import sqlite3
from contextlib import closing
from pathlib import Path
from typing import Any

import pytest
from conftest import CONTACT
from upstream import (
    DAY,
    EXPORT,
    EXPORTED,
    IMPORTER,
    NUTELLA,
    SPAGHETTI,
    UNKNOWN,
    UpdateFailed,
    Upstream,
    record,
)

from tinkeeper import offcopy, openfoodfacts
from tinkeeper.config import Settings
from tinkeeper.offcopy import find, read_status

GERMANY: dict[str, Any] = {"countries_tags": ["en:germany"]}
EVERYWHERE: dict[str, Any] = {
    "countries_tags": ["en:germany", "en:austria", "en:switzerland", "en:france"]
}
KEY = "io.github.paulgessinger.tinkeeper."


@pytest.fixture
def settings(tmp_path: Path) -> Settings:
    return Settings(
        data_dir=tmp_path, openfoodfacts_copy=True, openfoodfacts_importer=str(IMPORTER)
    )


@pytest.fixture
def upstream(upstream: Upstream) -> Upstream:
    upstream.export = [
        record(SPAGHETTI, "Spaghetti", **GERMANY),
        record(NUTELLA, "Nutella", categories_tags=["en:spreads"], **EVERYWHERE),
    ]
    return upstream


class Nights:
    """Publishes one night after the other."""

    def __init__(self, upstream: Upstream, folder: Path) -> None:
        self.upstream = upstream
        self.folder = folder
        self.count = 0

    def next(self, *options: str, changed: list[dict[str, Any]] | None = None) -> str:
        if self.count:
            self.upstream.changes.append(changed or [])
            self.upstream.now += DAY
        self.count += 1
        return self.upstream.publish(self.folder / str(self.count), *options)


@pytest.fixture
def nights(upstream: Upstream, tmp_path: Path) -> Nights:
    return Nights(upstream, tmp_path / "nights")


def files(upstream: Upstream, area: str) -> list[tuple[int | None, int, list[dict[str, Any]]]]:
    """From, to, and the products."""
    found: list[tuple[int | None, int, list[dict[str, Any]]]] = []
    for layer in json.loads(upstream.manifests[f"{area}-v1"])["layers"]:
        content = upstream.blobs[layer["digest"].removeprefix("sha256:")]
        assert len(content) == layer["size"]
        lines = lzma.decompress(content).decode().splitlines()
        times = {name.removeprefix(KEY): int(time) for name, time in layer["annotations"].items()}
        found.append((times.get("from"), times["to"], [json.loads(line) for line in lines]))
    return found


def codes(products: list[dict[str, Any]]) -> list[str]:
    return [product["code"] for product in products]


def names(settings: Settings) -> dict[str, str | None]:
    found = find(settings, [NUTELLA, SPAGHETTI, UNKNOWN])
    return {code: openfoodfacts.to_product_info(code, found[code]).name for code in sorted(found)}


# Making them


def test_first_files(upstream: Upstream, nights: Nights) -> None:
    nights.next()
    (world,) = files(upstream, "world")
    assert world[:2] == (None, upstream.now)
    assert codes(world[2]) == [NUTELLA, SPAGHETTI]
    # The countries are not in there, only what is shown of a product.
    nutella = {"code": NUTELLA, "lang": "de", "product_name": "Nutella"}
    assert world[2][0] == nutella | {"categories_tags": ["en:spreads"]}
    assert codes(files(upstream, "de")[0][2]) == [NUTELLA, SPAGHETTI]
    assert codes(files(upstream, "ch")[0][2]) == [NUTELLA]

    manifest = json.loads(upstream.manifests["de-v1"])
    assert manifest["annotations"][f"{KEY}covered"] == str(int(EXPORTED.timestamp()))
    assert manifest["annotations"]["org.opencontainers.image.licenses"] == "ODbL-1.0"
    assert manifest["annotations"]["org.opencontainers.image.created"] == "2026-12-22T10:00:00Z"
    assert upstream.blobs[manifest["config"]["digest"].removeprefix("sha256:")] == b"{}"


def test_only_changes_after_that(upstream: Upstream, nights: Nights) -> None:
    nights.next()
    upstream.requests.clear()
    changed = [
        # Not sold in Germany any more
        record(SPAGHETTI, "Spaghetti", 2000, countries_tags=["en:france"]),
        # Only a field has changed that is not used.
        upstream.export[1] | {"last_modified_t": 2000, "ingredients_text": "sugar"},
        record(UNKNOWN, "Soap", 2000, product_type="beauty"),
    ]
    nights.next(changed=changed)
    assert EXPORT not in upstream.requests
    now = upstream.now
    assert files(upstream, "de")[1:] == [(now - DAY, now, [{"code": SPAGHETTI, "deleted": True}])]
    assert [codes(products) for _, _, products in files(upstream, "fr")[1:]] == [[SPAGHETTI]]
    # Nothing is different for these, so there is no new file.
    assert len(files(upstream, "world")) == len(files(upstream, "ch")) == 1

    # Nothing new at all: the lists are written again, with the same files.
    before = {area: files(upstream, area) for area in ("world", "de", "ch")}
    upstream.now += DAY
    assert "no new changes" in upstream.publish(nights.folder / "again")
    assert len(list((nights.folder / "again" / "blobs").iterdir())) == 1
    assert before == {area: files(upstream, area) for area in before}


def test_all_products_are_read_again_after_a_month(upstream: Upstream, nights: Nights) -> None:
    """This also finds what was deleted."""
    upstream.export += [
        record(f"{n}".zfill(12) + _check_digit(n), "Other", **GERMANY) for n in range(1, 21)
    ]
    upstream.export += [record(UNKNOWN, "Tea", **GERMANY)]
    nights.next()
    for _ in range(29):
        assert "Reading all" not in nights.next()
    upstream.export = [it for it in upstream.export if it["code"] != UNKNOWN]
    assert "Reading all" in nights.next()
    base, step = files(upstream, "world")
    assert (base[0], base[1]) == (None, upstream.now)
    assert UNKNOWN not in codes(base[2])
    assert step[1:] == (upstream.now, [{"code": UNKNOWN, "deleted": True}])

    # A broken export must not delete everything.
    upstream.export = upstream.export[:5]
    with pytest.raises(UpdateFailed, match="looks wrong"):
        nights.next("--complete")
    nights.next("--start-over")
    assert len(files(upstream, "world")) == 1


def _check_digit(number: int) -> str:
    digits = [int(digit) for digit in reversed(str(number))]
    total = sum(digit * (1 if i % 2 else 3) for i, digit in enumerate(digits))
    return str(-total % 10)


def test_files_of_days_become_files_of_weeks(upstream: Upstream, nights: Nights) -> None:
    nights.next()
    for day in range(1, 23):
        changed = [record(SPAGHETTI, f"Day {day}", 1000 + day, **GERMANY)]
        nights.next(changed=changed)
    steps = files(upstream, "de")[1:]
    assert [(to - (since or 0)) // DAY for since, to, _ in steps] == [7] + [1] * 15
    (product,) = steps[0][2]
    assert product["product_name"] == "Day 7"


def test_missed_nights_need_the_export(upstream: Upstream, nights: Nights) -> None:
    nights.next()
    upstream.changes += [[], [], []]
    upstream.first = 6
    with pytest.raises(UpdateFailed, match="does not have all changes"):
        nights.next()
    assert EXPORT in upstream.requests


def test_an_error_is_not_a_reason_to_start_over(upstream: Upstream, nights: Nights) -> None:
    nights.next()
    upstream.is_registry_down = True
    with pytest.raises(UpdateFailed, match="cannot be reached"):
        nights.next()


# Filling the copy


def test_copy_from_the_files(
    settings: Settings, upstream: Upstream, nights: Nights, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("TINKEEPER_OPENFOODFACTS_CONTACT", CONTACT)
    nights.next()
    upstream.requests.clear()
    assert upstream.update(settings) == "Open Food Facts: 2 products\n"
    assert names(settings) == {NUTELLA: "Nutella", SPAGHETTI: "Spaghetti"}
    # Open Food Facts itself is not asked.
    (blob,) = upstream.requests[1:]
    assert (upstream.requests[0], blob in upstream.blobs) == ("world-v1", True)
    status = read_status(settings)
    assert (status.count, status.covered_until, status.error) == (2, EXPORTED, None)
    assert status.percent == 100

    changed = [
        record(NUTELLA, "Nuss-Nougat-Creme", 2000),
        record(SPAGHETTI, "Soap", 2000, product_type="beauty"),
        record(UNKNOWN, "Tee", 2000, product_name_en="Tea"),
    ]
    nights.next(changed=changed)
    upstream.requests.clear()
    upstream.update(settings)
    assert len(upstream.requests) == 2
    assert names(settings) == {NUTELLA: "Nuss-Nougat-Creme", UNKNOWN: "Tee"}
    assert [it["code"] for it in offcopy.search(settings, ["tea"], 3)] == [UNKNOWN]
    assert offcopy.search(settings, ["nutella"], 3) == []

    upstream.requests.clear()
    upstream.update(settings)
    assert upstream.requests == ["world-v1"]
    # Nothing stays but the copy.
    assert {path.name for path in settings.data_dir.iterdir()} <= {
        "nights",
        *(f"openfoodfacts.{end}" for end in ("sqlite3", "sqlite3-wal", "sqlite3-shm", "lock")),
    }


def test_a_new_base_replaces_everything(
    settings: Settings, upstream: Upstream, nights: Nights
) -> None:
    upstream.export += [record(UNKNOWN, "Tea")]
    nights.next()
    upstream.update(settings)
    upstream.export = [record(NUTELLA, "New", **EVERYWHERE), record("0036000291452", "First")]
    nights.next("--start-over")
    upstream.update(settings)
    assert names(settings) == {NUTELLA: "New"}
    assert list(find(settings, ["0036000291452"])) == ["0036000291452"]
    assert read_status(settings).count == 2


def test_outdated_files_and_the_changes_since(
    settings: Settings, upstream: Upstream, nights: Nights
) -> None:
    """As long as Open Food Facts has all changes since, the 14 GB are not needed."""
    nights.next()
    for day in range(5):
        upstream.changes.append([record(SPAGHETTI, f"Day {day}", 2000 + day)])
    upstream.now += 5 * DAY
    upstream.requests.clear()
    upstream.update(settings)
    assert EXPORT not in upstream.requests
    assert names(settings)[SPAGHETTI] == "Day 4"

    # When there are new files again, they take over.
    upstream.publish(nights.folder / "later")
    upstream.now += DAY
    upstream.changes.append([record(NUTELLA, "New", 5000)])
    upstream.publish(nights.folder / "latest")
    upstream.requests.clear()
    upstream.update(settings)
    assert "index.txt" not in upstream.requests
    assert names(settings) == {NUTELLA: "New", SPAGHETTI: "Day 4"}


def test_missing_files_are_waited_for(settings: Settings, upstream: Upstream) -> None:
    """The export is not worth it for a short failure."""
    upstream.is_registry_down = True
    for _ in range(2):
        with pytest.raises(UpdateFailed, match="cannot be reached"):
            upstream.update(settings, "--patience", "2")
    assert upstream.requests == []
    upstream.update(settings, "--patience", "2")
    assert EXPORT in upstream.requests
    assert read_status(settings).failures == 0


def test_a_damaged_file_is_not_used(settings: Settings, upstream: Upstream, nights: Nights) -> None:
    nights.next()
    (layer,) = json.loads(upstream.manifests["world-v1"])["layers"]
    hash = layer["digest"].removeprefix("sha256:")
    right = upstream.blobs[hash]
    for wrong in (right[:-1] + b"x", right[:-1], right + b"x"):
        upstream.blobs[hash] = wrong
        with pytest.raises(UpdateFailed, match="not what it should be"):
            upstream.update(settings, "--patience", "10")
    assert find(settings, [NUTELLA]) == {}
    upstream.blobs[hash] = right
    upstream.break_at = [40, 90]
    upstream.ranges.clear()
    upstream.update(settings)
    assert upstream.ranges == [None, "bytes=40-", "bytes=90-"]
    assert names(settings)[NUTELLA] == "Nutella"


def test_shared_downloads(settings: Settings, upstream: Upstream, nights: Nights) -> None:
    nights.next()
    folder = settings.data_dir / "downloads"
    options = ("--downloads", str(folder))
    upstream.update(settings, *options)
    (file,) = folder.iterdir()
    settings.openfoodfacts_path.unlink()
    upstream.requests.clear()
    upstream.update(settings, *options)
    assert upstream.requests == ["world-v1"]
    assert names(settings)[NUTELLA] == "Nutella"

    # A damaged one is replaced.
    file.write_bytes(b"This is not compressed.")
    settings.openfoodfacts_path.unlink()
    upstream.update(settings, *options)
    assert names(settings)[NUTELLA] == "Nutella"


def test_an_interrupted_base_is_loaded_again(
    settings: Settings, upstream: Upstream, nights: Nights
) -> None:
    nights.next()
    upstream.update(settings)
    with closing(sqlite3.connect(settings.openfoodfacts_path)) as db, db:
        db.execute("UPDATE state SET version = 1")
        db.execute("DELETE FROM products WHERE code = ?", [NUTELLA])
    upstream.update(settings)
    assert names(settings) == {NUTELLA: "Nutella", SPAGHETTI: "Spaghetti"}

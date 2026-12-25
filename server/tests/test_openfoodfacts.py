import json
from collections.abc import Callable
from pathlib import Path
from typing import Any
from uuid import UUID, uuid4

import httpx2
import pytest
from conftest import CONTACT
from pydantic import ValidationError

from tinkeeper.config import Settings
from tinkeeper.models import PackageShape, ProductInfo, Size, SizeUnit
from tinkeeper.openfoodfacts import (
    FIELDS,
    PICTURE_LIMIT,
    Client,
    Unavailable,
    to_product_info,
)

HOME, NEXT_DOOR = uuid4(), uuid4()
RECORDED = Path(__file__).parent / "openfoodfacts"
NUTELLA = "3017620422003"
JPEG = b"\xff\xd8\xff\xe0" + b"picture" * 100
PICTURE = "https://images.openfoodfacts.org/images/products/front.jpg"


def recorded(code: str) -> dict[str, Any]:
    return json.loads((RECORDED / f"{code}.json").read_text("utf-8"))


class Clock:
    def __init__(self) -> None:
        self.time = 1000.0

    def __call__(self) -> float:
        return self.time


@pytest.mark.parametrize(
    ("code", "name", "brand", "size", "shape", "category"),
    [
        (NUTELLA, "Nutella", "Ferrero", "400 g", "jar", "Confectionary-based spreads"),
        ("8076800195057", "Spaghetti Nº5", "Barilla", "500 g", "box", "Dry durum wheat pasta"),
        ("8076809513753", "Barilla PESTO alla GENOVESE", "Barilla", "190 g", "jar", "Green pestos"),
        (
            "7394376616228",
            "The original oat-ly barista edition oat drink",
            "Oatly",
            "1000 ml",
            "carton",
            "Oat-based drinks",
        ),
        (
            "3083680085304",
            "Petits Pois sélection 'tendres et fondants'",
            "Cassegrain",
            "400 g",
            "tin",
            "Canned peas",
        ),
    ],
)
def test_recorded_products(
    code: str, name: str, brand: str, size: str, shape: str, category: str
) -> None:
    info = to_product_info(code, recorded(code)["product"])
    assert (info.name, info.brand, info.shape) == (name, brand, shape)
    assert info.size and f"{info.size.value:g} {info.size.unit}" == size
    assert info.categories and info.categories[-1] == category
    assert info.picture == f"/api/v1/pictures/{code}"


@pytest.mark.parametrize(
    "junk",
    [None, "", " ", 0, -1, True, 10**400, float("nan"), [], [None, 3, {}], {}, {"a": 1}, "\ud800"],
)
def test_never_fails(junk: Any) -> None:
    info = to_product_info(NUTELLA, dict.fromkeys(FIELDS, junk))
    assert info == ProductInfo()
    info.model_dump_json()
    # One bad field does not spoil the others.
    for field in FIELDS:
        to_product_info(NUTELLA, recorded(NUTELLA)["product"] | {field: junk}).model_dump_json()


@pytest.mark.parametrize(
    ("payload", "name"),
    [
        ({"product_name": " Rösti \n &quot;Original&quot; "}, 'Rösti "Original"'),
        ({"product_name": "", "product_name_fr": "Lait", "product_name_de": "Milch"}, "Milch"),
        ({"product_name_en": "Milk", "product_name_fr": "Lait"}, "Lait"),
        ({"product_name": "x" * 500}, "x" * 200),
        ({"product_name": "a\x00b\ud800"}, "ab"),
    ],
)
def test_name(payload: dict[str, Any], name: str) -> None:
    assert to_product_info(NUTELLA, payload).name == name


@pytest.mark.parametrize(
    ("quantity", "value", "unit"),
    [
        ("400 g", 400, "g"),
        ("400 g e", 400, "g"),
        ("400g ℮", 400, "g"),
        ("1,5 l", 1500, "ml"),
        ("6 x 1 l", 6000, "ml"),
        ("6x33cl", 1980, "ml"),
        ("33 cl x 6", 1980, "ml"),
        ("2 x 6 x 33 cl", 3960, "ml"),
        ("75 cl", 750, "ml"),
        ("2.5kg", 2500, "g"),
        ("0,750 L", 750, "ml"),
        ("400 g (280 g net égoutté)", 400, "g"),
        ("1 kg (2 x 500 g)", 1000, "g"),
    ],
)
def test_size_from_text(quantity: str, value: float, unit: str) -> None:
    size = to_product_info(NUTELLA, {"quantity": quantity}).size
    assert size == Size(value=value, unit=SizeUnit(unit))


@pytest.mark.parametrize(
    "quantity",
    [
        "400",
        "ca. 400 g",
        "6 eggs, 318 g",
        "6 eggs (318 g)",
        "10 Stück (6 x 50 g)",
        "6 x 1 Stück",
        "6 large",
        "eggs",
        "1.5 pieces",
        "0 Stück",
        "1 Stück",
        "1 Ei",
        "10001 Stück",
        "x" * 90 + " 6 eggs",
        "1.000 g",
        "250 g + 50 g",
        "125 g (x 4)",
        "500 g (6 x 500 g)",
        "0 g",
        "12 oz",
        "400 g / 240 g",
        "0 x 5 g",
    ],
)
def test_unclear_size(quantity: str) -> None:
    assert to_product_info(NUTELLA, {"quantity": quantity}).size is None


@pytest.mark.parametrize(
    ("quantity", "count"),
    [
        ("10 Stück", 10),
        ("10 Stk.", 10),
        ("6 eggs", 6),
        ("6 pcs", 6),
        ("12 pièces", 12),
        ("12 pie\u0300ces", 12),
        ("6 Eier", 6),
        ("6 œufs", 6),
        ("6 oeufs", 6),
        ("6 αυγά", 6),
        ("6 ΑΥΓΆ", 6),
        (" 10STÜCK ", 10),
    ],
)
def test_pieces(quantity: str, count: int) -> None:
    pieces = Size(value=count, unit=SizeUnit.PIECES)
    assert to_product_info(NUTELLA, {"quantity": quantity}).size == pieces
    # The numbers alone do not say what they count.
    payload = {"quantity": quantity, "product_quantity": count}
    assert to_product_info(NUTELLA, payload).size == pieces
    # A weight comes first.
    payload = {"quantity": quantity, "product_quantity": 318, "product_quantity_unit": "g"}
    assert to_product_info(NUTELLA, payload).size == Size(value=318, unit=SizeUnit.GRAM)


@pytest.mark.parametrize("quantity", ["6 x 50 g", "300 g (6 x 50 g)"])
def test_multipacks_keep_their_weight(quantity: str) -> None:
    size = to_product_info(NUTELLA, {"quantity": quantity}).size
    assert size == Size(value=300, unit=SizeUnit.GRAM)


def test_size_from_numbers_first() -> None:
    payload = {"product_quantity": "1.5", "product_quantity_unit": "l", "quantity": "2 l"}
    assert to_product_info(NUTELLA, payload).size == Size(value=1500, unit=SizeUnit.MILLILITRE)
    del payload["product_quantity_unit"]
    assert to_product_info(NUTELLA, payload).size == Size(value=2000, unit=SizeUnit.MILLILITRE)


def test_categories() -> None:
    tags = ["en:plant-based-foods", "en:non-alcoholic-beverages", "fr:pates", "pt:cafeína", "en:Ü"]
    info = to_product_info(NUTELLA, {"categories_tags": tags})
    assert info.categories == ["Plant-based foods", "Non-alcoholic beverages"]


@pytest.mark.parametrize(
    ("payload", "shape"),
    [
        ({"packaging_tags": ["en:plastic", "en:film"]}, None),
        ({"packaging_tags": ["en:bottle-cap", "en:lid"]}, None),
        ({"packaging_tags": ["en:glass-jar-with-metal-lid"]}, "jar"),
        ({"packaging_tags": ["en:bag", "en:cardboard-box"]}, "box"),
        ({"packaging_tags": ["fr:boîte", "en:metal"]}, "tin"),
        ({"packaging_tags": ["fr:pot-en-verre"]}, "jar"),
        ({"packaging_tags": ["en:plastic-pot"]}, "tub"),
        ({"packaging_tags": ["de:Beutel"]}, "bag"),
        ({"packaging_tags": ["en:tubes"]}, "tube"),
        ({"packaging_tags": ["fr:boite-a-oeufs"]}, "tray"),
        ({"packagings": [{"shape": "en:bottle-cap"}, {"shape": "en:bottle"}]}, "bottle"),
        ({"packagings": [{"shape": "en:drink-can", "material": "en:aluminium"}]}, "can"),
        ({"packaging_tags": ["fr:canette"]}, "can"),
        ({"packaging_tags": ["en:doypack"]}, "pouch"),
        ({"packaging_tags": ["de:Netz"]}, "net"),
        ({"packaging_tags": ["en:shaker"]}, "shaker"),
        ({"packaging_tags": ["en:multipack", "en:pot"]}, "multipack"),
        ({"packaging_tags": ["de:Aluschale", "de:Karton"]}, "foil"),
        ({"packaging_tags": ["en:squeeze-bottle"]}, "squeeze"),
        ({"packaging_tags": ["de:Kanister"]}, "jerrycan"),
        ({"packaging_tags": ["en:canister"]}, "canister"),
        ({"packaging_tags": ["fr:seau", "en:plastic"]}, "bucket"),
        ({"categories_tags": ["en:sauces", "en:ketchup"]}, "squeeze"),
        ({"packaging_tags": ["en:plastic-cup"]}, "tub"),
        ({"categories_tags": ["en:dairies", "en:butters"]}, "butter"),
        ({"categories_tags": ["en:butters"], "packaging_tags": ["en:plastic-tub"]}, "tub"),
        ({"categories_tags": ["en:fresh-yeasts"]}, "butter"),
        ({"categories_tags": ["en:cheeses", "en:hard-cheeses"]}, "wedge"),
        ({"packagings": [{"shape": "en:jug", "material": "en:plastic"}]}, "jug"),
        ({"categories_tags": ["en:cheeses", "en:greek-cheeses", "en:feta"]}, "block"),
        ({"categories_tags": ["en:prepared-meats", "en:hams"]}, "pack"),
        ({"categories_tags": ["en:cheeses", "en:sliced-cheeses"]}, "pack"),
        ({"categories_tags": ["en:ice-creams", "en:ice-cream-cones"]}, "cone"),
        ({"packaging_tags": ["en:plastic-clamshell"]}, "clamshell"),
        ({"categories_tags": ["en:fruits", "en:bananas"]}, "bunch"),
        ({"categories_tags": ["en:fruits", "en:apples"]}, "fruit"),
        ({"categories_tags": ["en:vegetables", "en:cauliflowers"]}, "head"),
        ({"categories_tags": ["en:sausages", "en:salamis"]}, "sausage"),
        ({"categories_tags": ["en:canned-foods", "en:canned-tomatoes"]}, "tin"),
        ({"categories_tags": ["en:beverages", "en:wines"]}, "wine"),
        ({"packaging_tags": ["en:glass-bottle"], "categories_tags": ["en:wines"]}, "wine"),
        ({"packaging_tags": ["en:bottle"], "categories_tags": ["en:beers", "en:lagers"]}, "beer"),
        ({"packaging_tags": ["en:drink-can"], "categories_tags": ["en:beers"]}, "can"),
        ({"packaging_tags": ["en:plastic-bottle"], "categories_tags": ["en:sodas"]}, "soda"),
        ({"packaging_tags": ["en:bottle"], "categories_tags": ["en:sodas", "en:colas"]}, "soda"),
        ({"packaging_tags": ["de:Glasflasche"], "categories_tags": ["en:sodas"]}, "sodaglass"),
        (
            {
                "packagings": [{"shape": "en:bottle", "material": "en:clear-glass"}],
                "categories_tags": ["en:sodas"],
            },
            "sodaglass",
        ),
        ({"packaging_tags": ["en:drink-can"], "categories_tags": ["en:sodas"]}, "can"),
        ({"categories_tags": ["en:sodas"]}, None),
        ({"packaging_tags": ["de:Bierkasten"], "categories_tags": ["en:beers"]}, "crate"),
        ({"packaging_tags": ["en:jar"], "categories_tags": ["en:canned-foods"]}, "jar"),
        ({"categories_tags": ["en:canned-foods", "en:canned-tunas"]}, "flattin"),
        (
            {"packaging_tags": ["en:metal-can"], "categories_tags": ["en:canned-sardines"]},
            "flattin",
        ),
        ({"packaging_tags": ["en:jar"], "categories_tags": ["en:canned-anchovies"]}, "jar"),
        ({"packaging_tags": ["en:plastic-tray"]}, "filmtray"),
        ({"packaging_tags": ["fr:barquette"]}, "filmtray"),
        ({"packaging_tags": ["de:Schale"]}, "filmtray"),
        ({"packaging_tags": ["en:egg-tray"]}, "tray"),
        ({"packaging_tags": ["en:tray"], "categories_tags": ["en:eggs"]}, "tray"),
        ({"packaging_tags": ["de:Eierkarton"]}, "tray"),
        ({"packaging_tags": ["fr:gourde"]}, "spout"),
        ({"packaging_tags": ["de:Quetschbeutel"]}, "spout"),
        ({"packaging_tags": ["en:spout-pouch"]}, "spout"),
        ({"packaging_tags": ["de:Tütchen"]}, "sachet"),
        ({"categories_tags": ["en:baking-powders"]}, "sachet"),
        ({"packaging_tags": ["en:sachet"], "categories_tags": ["en:dry-yeasts"]}, "sachet"),
        ({"packaging_tags": ["fr:sachet-plastique"], "categories_tags": ["en:rices"]}, "bag"),
        ({"packaging_tags": ["de:Gefrierbeutel"]}, "zipbag"),
        ({"categories_tags": ["en:cheeses", "en:camemberts"]}, "wheel"),
        ({"categories_tags": ["en:cheeses", "en:bries"]}, "wheel"),
        ({"packaging_tags": ["de:Metzgerpapier"]}, "parcel"),
        ({"packaging_tags": ["en:butcher-paper"]}, "parcel"),
        ({"categories_tags": ["en:doughs", "en:puff-pastries"]}, "roll"),
        ({"packaging_tags": ["de:Rolle"]}, "roll"),
        ({"packaging_tags": ["en:vacuum-pack"]}, "vacuum"),
        ({"packaging_tags": ["de:Vakuumbeutel"]}, "vacuum"),
        ({"packaging_tags": ["fr:sous-vide"]}, "vacuum"),
        ({"categories_tags": ["en:smoked-salmons"]}, "vacuum"),
        ({"packaging_tags": ["en:bag-in-box"]}, "baginbox"),
        ({"packaging_tags": ["fr:cubi"], "categories_tags": ["en:wines"]}, "baginbox"),
        ({"packaging_tags": ["en:six-pack"], "categories_tags": ["en:beers"]}, "sixpack"),
        ({"packaging_tags": ["de:Sechserpack"], "categories_tags": ["en:waters"]}, "sixpack"),
        (
            {
                "packaging_tags": ["en:glass-bottle"],
                "categories_tags": ["en:wines", "en:sparkling-wines", "en:champagnes"],
            },
            "sparkling",
        ),
        (
            {"packaging_tags": ["en:glass-bottle"], "categories_tags": ["en:spirits", "en:gins"]},
            "spirits",
        ),
        ({"packaging_tags": ["en:aerosol-can"], "categories_tags": ["en:whipped-creams"]}, "spray"),
        ({"packaging_tags": ["de:Sprühdose"]}, "spray"),
        (
            {
                "packaging_tags": ["en:glass-bottle"],
                "categories_tags": ["en:sauces", "en:soy-sauces"],
            },
            "dasher",
        ),
        ({"packaging_tags": ["de:Gewürzmühle"], "categories_tags": ["en:spices"]}, "mill"),
        ({"packaging_tags": ["fr:moulin-en-verre"], "categories_tags": ["en:salts"]}, "mill"),
        ({"packaging_tags": ["de:Bügelglas"], "categories_tags": ["en:jams"]}, "clipjar"),
        ({"packaging_tags": ["en:clip-jar"]}, "clipjar"),
        (
            {"packaging_tags": ["en:cardboard-box"], "categories_tags": ["en:coffee-capsules"]},
            "capsules",
        ),
        ({"packaging_tags": ["fr:dosettes", "en:cardboard-box"]}, "capsules"),
        (
            {
                "packaging_tags": ["en:plastic-bag"],
                "categories_tags": ["en:dry-pastas", "en:spaghetti"],
            },
            "spaghetti",
        ),
        (
            {
                "packaging_tags": ["en:cardboard-box"],
                "categories_tags": ["en:dry-pastas", "en:spaghetti"],
            },
            "box",
        ),
        ({"categories_tags": ["en:vegetables", "en:carrots"]}, "veg"),
        ({"categories_tags": ["en:vegetables", "en:garlic"]}, "bulb"),
        ({"categories_tags": ["en:herbs", "en:fresh-herbs"]}, "herbpot"),
        ({"categories_tags": ["en:breads", "en:baguettes"]}, "baguette"),
        ({"categories_tags": ["en:breads", "en:bread-rolls"]}, "bun"),
        ({"categories_tags": ["en:frozen-foods", "en:ice-cream-bars"]}, "popsicle"),
        ({"categories_tags": ["en:snacks"]}, None),
    ],
)
def test_shape(payload: dict[str, Any], shape: str | None) -> None:
    assert to_product_info(NUTELLA, payload).shape == (PackageShape(shape) if shape else None)


@pytest.mark.parametrize(
    "url",
    [
        "http://images.openfoodfacts.org/a.jpg",
        "https://example.org/a.jpg",
        "https://openfoodfacts.org.example.org/a.jpg",
        "https://notopenfoodfacts.org/a.jpg",
        "https://images.openfoodfacts.org@example.org/a.jpg",
        "https://images.openfoodfacts.org:8443/a.jpg",
        "file:///etc/passwd",
        "https://[",
    ],
)
def test_only_trusted_pictures(url: str) -> None:
    assert to_product_info(NUTELLA, {"image_front_small_url": url}).picture is None


def answering(
    answer: Callable[[httpx2.Request], httpx2.Response], clock: Clock | None = None
) -> tuple[Client, list[httpx2.Request], Clock]:
    clock = clock or Clock()
    requests: list[httpx2.Request] = []

    def handle(request: httpx2.Request) -> httpx2.Response:
        requests.append(request)
        return answer(request)

    return Client(httpx2.MockTransport(handle), clock), requests, clock


def test_fetch() -> None:
    client, requests, _ = answering(lambda _: httpx2.Response(200, json=recorded(NUTELLA)))
    assert client.fetch(NUTELLA, HOME, CONTACT) == recorded(NUTELLA)["product"]
    (request,) = requests
    assert request.url.host == "world.openfoodfacts.org"
    assert request.url.path == f"/api/v2/product/{NUTELLA}"
    assert request.url.params["fields"] == ",".join(FIELDS)
    assert request.headers.get_list("User-Agent") == ["Tinkeeper/0.1 (cook@example.com)"]


def test_nothing_is_sent_without_a_contact_address() -> None:
    working = False
    client, requests, clock = answering(
        lambda _: httpx2.Response(200, json=recorded(NUTELLA)) if working else httpx2.Response(503)
    )
    for _ in range(100):
        with pytest.raises(Unavailable):
            client.fetch(NUTELLA, HOME, None)
    assert requests == []
    # That counts neither for the limit nor as a failure.
    with pytest.raises(Unavailable):
        client.fetch(NUTELLA, HOME, CONTACT)
    assert len(requests) == 1
    with pytest.raises(Unavailable):
        client.fetch(NUTELLA, HOME, None)
    working = True
    clock.time += 10
    for _ in range(9):
        assert client.fetch(NUTELLA, HOME, CONTACT)


@pytest.mark.parametrize("status", [200, 404])
def test_fetch_not_found(status: int) -> None:
    body = recorded("4000000002741")
    client, _, _ = answering(lambda _: httpx2.Response(status, json=body))
    assert client.fetch("4000000002741", HOME, CONTACT) is None


@pytest.mark.parametrize(
    "response",
    [
        httpx2.Response(429),
        httpx2.Response(503, json={"status": 0}),
        httpx2.Response(404, text="<html>Not Found</html>"),
        httpx2.Response(200, text="<html>Maintenance</html>"),
        httpx2.Response(200, json=[]),
        httpx2.Response(200, json={"status": 1, "product": None}),
        httpx2.Response(302, headers={"Location": "https://example.org/"}),
    ],
)
def test_errors_are_not_answers(response: httpx2.Response) -> None:
    client, requests, _ = answering(lambda _: response)
    with pytest.raises(Unavailable):
        client.fetch(NUTELLA, HOME, CONTACT)
    with pytest.raises(Unavailable):
        client.fetch(NUTELLA, HOME, CONTACT)
    assert len(requests) == 1


def test_delays_increase_until_it_works() -> None:
    working = False

    def answer(request: httpx2.Request) -> httpx2.Response:
        if working:
            return httpx2.Response(200, json=recorded(NUTELLA))
        raise httpx2.ReadTimeout("Too slow", request=request)

    client, requests, clock = answering(answer)
    for sent, delay in enumerate((10, 20, 40), start=1):
        with pytest.raises(Unavailable):
            client.fetch(NUTELLA, HOME, CONTACT)
        clock.time += delay - 1
        with pytest.raises(Unavailable):
            client.fetch(NUTELLA, HOME, CONTACT)
        assert len(requests) == sent
        clock.time += 1
    working = True
    assert client.fetch(NUTELLA, HOME, CONTACT)
    working = False
    with pytest.raises(Unavailable):
        client.fetch(NUTELLA, HOME, CONTACT)
    clock.time += 10
    working = True
    assert client.fetch(NUTELLA, HOME, CONTACT)


def test_obeys_retry_after() -> None:
    client, requests, clock = answering(
        lambda _: httpx2.Response(429, headers={"Retry-After": "120"})
    )
    for seconds, sent in ((0, 1), (119, 1), (1, 2)):
        clock.time += seconds
        with pytest.raises(Unavailable):
            client.fetch(NUTELLA, HOME, CONTACT)
        assert len(requests) == sent


def test_at_most_15_requests_per_minute() -> None:
    client, requests, clock = answering(lambda _: httpx2.Response(200, json=recorded(NUTELLA)))
    times: list[tuple[float, UUID]] = []
    for second in range(300):
        clock.time += 1
        household = (HOME, NEXT_DOOR)[second % 2]
        try:
            client.fetch(NUTELLA, household, CONTACT)
            times.append((clock.time, household))
        except Unavailable:
            pass
    assert len(times) == len(requests) >= 60
    for household, limit in ((None, 15), (HOME, 10), (NEXT_DOOR, 10)):
        own = [time for time, asker in times if household in (None, asker)]
        assert all(later - earlier > 60 for earlier, later in zip(own, own[limit:], strict=False))


def test_one_household_leaves_some_for_others() -> None:
    client, requests, clock = answering(lambda _: httpx2.Response(200, json=recorded(NUTELLA)))
    for _ in range(10):
        assert client.fetch(NUTELLA, HOME, CONTACT)
    with pytest.raises(Unavailable):
        client.fetch(NUTELLA, HOME, CONTACT)
    for _ in range(5):
        assert client.fetch(NUTELLA, NEXT_DOOR, CONTACT)
    with pytest.raises(Unavailable):
        client.fetch(NUTELLA, NEXT_DOOR, CONTACT)
    assert len(requests) == 15
    clock.time += 63
    assert client.fetch(NUTELLA, HOME, CONTACT)


@pytest.mark.parametrize(
    ("content", "suffix"),
    [
        (JPEG, ".jpg"),
        (b"\x89PNG\r\n\x1a\n" + b"0" * 20, ".png"),
        (b"RIFF\x00\x00\x00\x00WEBPVP8 ", ".webp"),
    ],
)
@pytest.mark.parametrize(
    ("contact", "sent"),
    [(None, "Tinkeeper/0.1"), (CONTACT, "Tinkeeper/0.1 (cook@example.com)")],
)
def test_picture(
    tmp_path: Path, content: bytes, suffix: str, contact: str | None, sent: str
) -> None:
    client, requests, _ = answering(lambda _: httpx2.Response(200, content=content))
    folder = tmp_path / "pictures"
    for _ in range(2):
        path = client.fetch_picture(NUTELLA, {"image_front_small_url": PICTURE}, folder, contact)
        assert path == folder / f"{NUTELLA}{suffix}"
        assert path and path.read_bytes() == content
    assert [request.headers["User-Agent"] for request in requests] == [sent]
    assert list(folder.iterdir()) == [folder / f"{NUTELLA}{suffix}"]


@pytest.mark.parametrize(
    "response",
    [
        httpx2.Response(404),
        httpx2.Response(302, headers={"Location": "https://example.org/a.jpg"}),
        httpx2.Response(200, content=b"<svg onload='alert(1)'/>"),
        httpx2.Response(200, content=b""),
        httpx2.Response(200, content=JPEG + b"0" * PICTURE_LIMIT),
    ],
)
def test_bad_picture_is_retried_later(tmp_path: Path, response: httpx2.Response) -> None:
    good = False
    client, requests, clock = answering(
        lambda _: httpx2.Response(200, content=JPEG) if good else response
    )
    payload = {"image_front_small_url": PICTURE}
    assert client.fetch_picture(NUTELLA, payload, tmp_path, CONTACT) is None
    assert list(tmp_path.iterdir()) == []
    good = True
    assert client.fetch_picture(NUTELLA, payload, tmp_path, CONTACT) is None
    assert len(requests) == 1
    clock.time += 60
    assert client.fetch_picture(NUTELLA, payload, tmp_path, CONTACT)


# The contact address


@pytest.mark.parametrize(
    ("typed", "expected"),
    [
        (None, None),
        ("", None),
        (CONTACT, CONTACT),
        (
            "Ada.O'Hara+food@mail.xn--bcher-kva.example",
            "Ada.O'Hara+food@mail.xn--bcher-kva.example",
        ),
    ],
)
def test_contact_address(
    monkeypatch: pytest.MonkeyPatch, typed: str | None, expected: str | None
) -> None:
    if typed is None:
        monkeypatch.delenv("TINKEEPER_OPENFOODFACTS_CONTACT")
    else:
        monkeypatch.setenv("TINKEEPER_OPENFOODFACTS_CONTACT", typed)
    assert Settings().openfoodfacts_contact == expected


@pytest.mark.parametrize(
    "typed",
    [
        " ",
        "cook",
        "@example.com",
        "cook@",
        "cook@home",
        "cook@192.0.2.1",
        "cook@example..com",
        "cook@@example.com",
        "cook@example.com\n",
        "\ncook@example.com",
        "cook@example.com\r\nX-Other: 1",
        "cook\x00@example.com",
        "cook\x7f@example.com",
        "co ok@example.com",
        "cook@example.com, ada@example.com",
        "Cook <cook@example.com>",
        "(cook)@example.com",
        "cook@example.com)",
        "cook@[192.0.2.1]",
        "{cook}@example.com",
        '"cook"@example.com',
        "cook\\@example.com",
        "köchin@example.com",
        "cook@bücher.example",
        "c" * 250 + "@example.com",
    ],
)
def test_wrong_contact_address(typed: str) -> None:
    with pytest.raises(ValidationError, match="has to be an email address") as error:
        Settings(openfoodfacts_contact=typed)
    # It would be in the log.
    assert "input_value" not in str(error.value)


def test_errors_of_other_settings_do_not_show_the_contact_address() -> None:
    with pytest.raises(ValidationError) as error:
        Settings(dev_login=True, public_url="https://food.example.org")
    assert "cook" not in str(error.value)

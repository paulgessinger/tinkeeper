"""Open Food Facts: asking its API, and converting its records to ``ProductInfo``."""

import html
import math
import os
import re
import time
import unicodedata
from collections import deque
from collections.abc import Callable, Iterable
from pathlib import Path
from tempfile import NamedTemporaryFile
from threading import BoundedSemaphore, Lock
from typing import Any, cast
from uuid import UUID

import httpx2

from tinkeeper.models import PackageShape, ProductInfo, Size, SizeUnit

SOURCE = "openfoodfacts"

API = "https://world.openfoodfacts.org/api/v2/product"
USER_AGENT = "Tinkeeper/0.1"
FIELDS = (
    "code",
    "lang",
    "product_name",
    "product_name_de",
    "product_name_fr",
    "product_name_en",
    "brands",
    "quantity",
    "product_quantity",
    "product_quantity_unit",
    "categories_tags",
    "packaging_tags",
    "packagings",
    "image_front_small_url",
    "image_front_url",
)


# Converting records. They are typed in by volunteers, so any field can hold anything.


def to_product_info(code: str, payload: dict[str, Any]) -> ProductInfo:
    """Never fails: what cannot be understood becomes ``None``."""
    names = ("product_name", "product_name_de", "product_name_fr", "product_name_en")
    brands = payload.get("brands")
    return ProductInfo(
        name=next((name for key in names if (name := _text(payload.get(key)))), None),
        brand=_text(brands.split(",")[0]) if isinstance(brands, str) else None,
        size=_size(payload),
        categories=_categories(payload) or None,
        shape=_shape(payload),
        picture=f"/api/v1/pictures/{code}" if picture_url(payload) else None,
    )


def _text(value: object) -> str | None:
    if not isinstance(value, str):
        return None
    value = html.unescape(value)
    # Drops control characters and broken Unicode, which could not be sent to the app.
    value = "".join(c for c in value if c.isprintable() or c.isspace())
    return " ".join(value.split())[:200].strip() or None


def _strings(value: object) -> list[str]:
    if not isinstance(value, list):
        return []
    return [item for item in cast(list[object], value) if isinstance(item, str)]


_UNITS: dict[str, tuple[float, SizeUnit]] = {
    "g": (1, SizeUnit.GRAM),
    "gr": (1, SizeUnit.GRAM),
    "gram": (1, SizeUnit.GRAM),
    "grams": (1, SizeUnit.GRAM),
    "gramm": (1, SizeUnit.GRAM),
    "gramme": (1, SizeUnit.GRAM),
    "grammes": (1, SizeUnit.GRAM),
    "kg": (1000, SizeUnit.GRAM),
    "ml": (1, SizeUnit.MILLILITRE),
    "cl": (10, SizeUnit.MILLILITRE),
    "dl": (100, SizeUnit.MILLILITRE),
    "l": (1000, SizeUnit.MILLILITRE),
    "liter": (1000, SizeUnit.MILLILITRE),
    "litre": (1000, SizeUnit.MILLILITRE),
    "litres": (1000, SizeUnit.MILLILITRE),
}
_QUANTITY = re.compile(
    r"((?:[0-9]{1,4}\s*[x×*]\s*)*)"  # 6 x
    r"([0-9]{1,6}(?:[.,][0-9]{1,4})?)\s*([a-z]+)\.?"  # 1,5 l
    r"(?:\s*[x×*]\s*([0-9]{1,4}))?"  # x 6
    r"\s*[e℮]?",
)
_MULTIPLE = re.compile(r"[x×*]\s*[0-9]|[0-9]\s*[x×*]")


def _size(payload: dict[str, Any]) -> Size | None:
    quantity = payload.get("product_quantity")
    unit = payload.get("product_quantity_unit")
    if (
        isinstance(quantity, int | float | str)
        and not isinstance(quantity, bool)
        and isinstance(unit, str)
    ):
        try:
            size = _in_base_unit(float(quantity), unit.strip().casefold())
        except ValueError, OverflowError:
            size = None
        if size:
            return size
    text = payload.get("quantity")
    if not isinstance(text, str) or len(text) > 100:
        return None
    return _parse_quantity(text) or _parse_pieces(text)


def _in_base_unit(value: float, unit: str) -> Size | None:
    if unit not in _UNITS or not math.isfinite(value):
        return None
    factor, base = _UNITS[unit]
    value = round(value * factor, 3)
    return Size(value=value, unit=base) if 0.001 <= value <= 1_000_000 else None


def _parse_quantity(text: str) -> Size | None:
    """The total of a multipack. ``None`` if there is more than one way to read it."""
    text = text.strip().casefold()
    note = ""
    if match := re.fullmatch(r"([^()]+)\(([^()]*)\)[\s.e℮]*", text):
        text, note = match[1].strip(), match[2].strip()
    match = re.fullmatch(_QUANTITY, text)
    if match is None:
        return None
    before, number, unit, after = match.groups()
    if re.fullmatch(r"[1-9][0-9]*[.,][0-9]{3}", number):
        return None  # 1.000 can be one or a thousand
    count = math.prod(int(n) for n in re.findall(r"[0-9]+", f"{before} {after or ''}"))
    size = _in_base_unit(count * float(number.replace(",", ".")), unit)
    # "1 kg (2 x 500 g)" is clear, "125 g (x 4)" is not.
    if _MULTIPLE.search(note) and _parse_quantity(note) != size:
        return None
    return size


# In lower case and without accents. Eggs are what is most often sold by number.
_PIECES = frozenset(
    [
        *("piece", "pieces", "pc", "pcs", "egg", "eggs"),
        *("stuck", "stucke", "stk", "stck", "ei", "eier"),
        *("oeuf", "oeufs", "œuf", "œufs"),  # "pièces" is like the English word
        *("pezzo", "pezzi", "pz", "uovo", "uova"),
        *("pieza", "piezas", "huevo", "huevos"),
        *("stuks", "eieren"),
        *("τεμαχιο", "τεμαχια", "τεμ", "αυγο", "αυγα"),
    ]
)


def _parse_pieces(text: str) -> Size | None:
    """Only if it says nothing else: "10 Stück", but neither "10" nor "6 eggs, 318 g".

    One piece says nothing about the size, and is often something that is weighed.
    """
    match = re.fullmatch(r"([0-9]{1,5})\s*([^\W\d_]+)\.?", _without_accents(text.strip()))
    if match is None or match[2] not in _PIECES or not 2 <= int(match[1]) <= 10_000:
        return None
    return Size(value=int(match[1]), unit=SizeUnit.PIECES)


def _without_accents(text: str) -> str:
    """In lower case."""
    decomposed = unicodedata.normalize("NFKD", text.casefold())
    return "".join(c for c in decomposed if not unicodedata.combining(c))


def _categories(payload: dict[str, Any]) -> list[str]:
    """Most general first, as they come. Tags without an English name are left out."""
    result: list[str] = []
    for tag in _english_categories(payload):
        name = " ".join(tag.replace("-", " ").split())
        name = re.sub(r"\bnon ", "non-", name.replace(" based", "-based"))
        name = name[0].upper() + name[1:]
        if name not in result:
            result.append(name)
    return result


def _english_categories(payload: dict[str, Any]) -> list[str]:
    tags = _strings(payload.get("categories_tags"))
    return [t[3:] for t in tags if re.fullmatch(r"en:(?=.*[a-z])[a-z0-9][a-z0-9-]{1,99}", t)]


# Package shapes. If several fit, the first one in this list wins: what is around the
# food (a jar) before what several of them are sold in (a box).
_SHAPE_WORDS: tuple[tuple[PackageShape, frozenset[str]], ...] = (
    (
        PackageShape.CARTON,
        frozenset(
            [
                "tetra",
                "tetrapak",
                "tetrabrik",
                "elopak",
                "combibloc",
                "brick",
                "brik",
                "brique",
                "getrankekarton",
            ]
        ),
    ),
    (
        PackageShape.SPRAY,
        frozenset(["aerosol", "spray", "spruhdose", "spruhflasche", "vaporisateur"]),
    ),
    (PackageShape.CAN, frozenset(["canette", "getrankedose"])),
    (
        PackageShape.TIN,
        frozenset(["can", "tin", "dose", "dosen", "konservendose", "blechdose"]),
    ),
    (PackageShape.CLIPJAR, frozenset(["bugelglas", "weckglas", "clipjar", "bailjar"])),
    (
        PackageShape.JAR,
        frozenset(["jar", "bocal", "bocaux", "konservenglas", "schraubglas", "einmachglas"]),
    ),
    (PackageShape.SIXPACK, frozenset(["sixpack", "sechserpack", "sechsertrager"])),
    (PackageShape.CRATE, frozenset(["bierkasten", "getrankekasten"])),
    (PackageShape.JERRYCAN, frozenset(["jerrycan", "kanister", "bidon"])),
    (PackageShape.SQUEEZE, frozenset(["squeeze"])),
    (
        PackageShape.BOTTLE,
        frozenset(["bottle", "bouteille", "flasche", "glasflasche", "plastikflasche", "flacon"]),
    ),
    (PackageShape.JUG, frozenset(["jug"])),
    (PackageShape.TUBE, frozenset({"tube"})),
    (
        PackageShape.MILL,
        frozenset(
            ["grinder", "mill", "muhle", "gewurzmuhle", "pfeffermuhle", "salzmuhle", "moulin"]
        ),
    ),
    (PackageShape.SHAKER, frozenset(["shaker", "streuer", "saupoudreur"])),
    (PackageShape.PUNNET, frozenset(["punnet"])),
    (PackageShape.CLAMSHELL, frozenset(["clamshell"])),
    (PackageShape.MULTIPACK, frozenset(["multipack"])),
    (PackageShape.CANISTER, frozenset(["canister"])),
    (PackageShape.BUCKET, frozenset(["bucket", "eimer", "seau", "seaux"])),
    (PackageShape.HERBPOT, frozenset(["blumentopf", "krautertopf", "kraeutertopf", "plantpot"])),
    (PackageShape.TUB, frozenset(["tub", "pot", "cup", "becher", "plastikbecher", "gobelet"])),
    (PackageShape.FOIL, frozenset(["aluschale"])),
    (PackageShape.TRAY, frozenset(["eierkarton", "eierschachtel"])),
    (PackageShape.FILMTRAY, frozenset(["tray", "barquette", "schale"])),
    (PackageShape.BAGINBOX, frozenset(["baginbox", "bib", "cubi", "cubitainer", "zapfbox"])),
    (
        PackageShape.CAPSULES,
        frozenset(["pod", "kapsel", "kapseln", "kaffeekapsel", "kaffeekapseln", "dosette"]),
    ),
    (PackageShape.BOX, frozenset(["box", "boite", "schachtel", "faltschachtel", "etui"])),
    (PackageShape.SPOUT, frozenset(["gourde", "quetschbeutel", "spout"])),
    (
        PackageShape.VACUUM,
        frozenset(["vacuum", "vakuum", "vakuumverpackung", "vakuumbeutel", "vakuumpackung"]),
    ),
    (PackageShape.PARCEL, frozenset(["metzgerpapier"])),
    (PackageShape.ROLL, frozenset(["roll", "rolle", "rouleau", "rouleaux"])),
    (PackageShape.POUCH, frozenset(["pouch", "doypack", "standbeutel"])),
    (PackageShape.NET, frozenset(["net", "netz", "filet"])),
    (PackageShape.SACHET, frozenset(["tutchen", "beutelchen"])),
    (PackageShape.ZIPBAG, frozenset(["ziplock", "ziploc", "zipbag", "gefrierbeutel"])),
    (PackageShape.BAG, frozenset(["bag", "sachet", "beutel", "plastikbeutel", "tute", "sac"])),
)
_PARTS = frozenset(
    [
        "lid",
        "cap",
        "cork",
        "couvercle",
        "bouchon",
        "capsule",
        "opercule",
        "deckel",
        "verschluss",
        "seal",
        "label",
        "etikett",
        "etiquette",
        "sleeve",
        "straw",
    ]
)
_GLASS = frozenset(["glass", "verre", "glas"])
_METAL = frozenset(
    ["metal", "metall", "steel", "acier", "stahl", "aluminium", "tinplate", "weissblech"]
)
_CARDBOARD = frozenset(["cardboard", "carton", "karton", "pappe"])
_CONSERVED = frozenset(["canned", "conserve", "konserve"])

# Only where one shape is usual.
_CATEGORY_SHAPES: dict[str, PackageShape] = {
    "waters": PackageShape.BOTTLE,
    "wines": PackageShape.WINE,
    "sparkling-wines": PackageShape.SPARKLING,
    "champagnes": PackageShape.SPARKLING,
    "proseccos": PackageShape.SPARKLING,
    "cavas": PackageShape.SPARKLING,
    "cremants": PackageShape.SPARKLING,
    "sekts": PackageShape.SPARKLING,
    "spirits": PackageShape.SPIRITS,
    "whiskies": PackageShape.SPIRITS,
    "gins": PackageShape.SPIRITS,
    "rums": PackageShape.SPIRITS,
    "vodkas": PackageShape.SPIRITS,
    "liqueurs": PackageShape.SPIRITS,
    "brandies": PackageShape.SPIRITS,
    "eaux-de-vie": PackageShape.SPIRITS,
    "schnapps": PackageShape.SPIRITS,
    "beers": PackageShape.BEER,
    "cooking-sprays": PackageShape.SPRAY,
    "vinegars": PackageShape.BOTTLE,
    "vegetable-oils": PackageShape.BOTTLE,
    "olive-oils": PackageShape.BOTTLE,
    "soy-sauces": PackageShape.DASHER,
    "hot-sauces": PackageShape.DASHER,
    "worcestershire-sauces": PackageShape.DASHER,
    "fish-sauces": PackageShape.DASHER,
    "teriyaki-sauces": PackageShape.DASHER,
    "balsamic-glazes": PackageShape.DASHER,
    "ketchup": PackageShape.SQUEEZE,
    "jams": PackageShape.JAR,
    "honeys": PackageShape.JAR,
    "pestos": PackageShape.JAR,
    "pickles": PackageShape.JAR,
    "chocolate-spreads": PackageShape.JAR,
    "uht-milks": PackageShape.CARTON,
    "plant-based-milk-alternatives": PackageShape.CARTON,
    "fruit-juices": PackageShape.CARTON,
    "breakfast-cereals": PackageShape.BOX,
    "dry-pastas": PackageShape.BOX,
    "spaghetti": PackageShape.SPAGHETTI,
    "spaghettis": PackageShape.SPAGHETTI,
    "linguine": PackageShape.SPAGHETTI,
    "bucatini": PackageShape.SPAGHETTI,
    "fettuccine": PackageShape.SPAGHETTI,
    "tagliatelle": PackageShape.SPAGHETTI,
    "soba-noodles": PackageShape.SPAGHETTI,
    "coffee-capsules": PackageShape.CAPSULES,
    "coffee-pods": PackageShape.CAPSULES,
    "espresso-capsules": PackageShape.CAPSULES,
    "tea-capsules": PackageShape.CAPSULES,
    "frozen-pizzas": PackageShape.BOX,
    "fish-fingers": PackageShape.BOX,
    "tea-bags": PackageShape.BOX,
    "yogurts": PackageShape.TUB,
    "margarines": PackageShape.TUB,
    "ice-cream-tubs": PackageShape.TUB,
    "energy-drinks": PackageShape.CAN,
    "salts": PackageShape.SHAKER,
    "eggs": PackageShape.TRAY,
    "strawberries": PackageShape.PUNNET,
    "blueberries": PackageShape.PUNNET,
    "butters": PackageShape.BUTTER,
    "salted-butters": PackageShape.BUTTER,
    "unsalted-butters": PackageShape.BUTTER,
    "fresh-yeasts": PackageShape.BUTTER,
    "chocolate-bars": PackageShape.BAR,
    "breads": PackageShape.LOAF,
    "baguettes": PackageShape.BAGUETTE,
    "garlic-breads": PackageShape.BAGUETTE,
    "bread-rolls": PackageShape.BUN,
    "buns": PackageShape.BUN,
    "burger-buns": PackageShape.BUN,
    "brioche-buns": PackageShape.BUN,
    "puff-pastries": PackageShape.ROLL,
    "pizza-doughs": PackageShape.ROLL,
    "shortcrust-pastries": PackageShape.ROLL,
    "pie-doughs": PackageShape.ROLL,
    "hard-cheeses": PackageShape.WEDGE,
    "camemberts": PackageShape.WHEEL,
    "bries": PackageShape.WHEEL,
    "soft-cheeses-with-bloomy-rind": PackageShape.WHEEL,
    "tommes": PackageShape.WHEEL,
    "feta": PackageShape.BLOCK,
    "halloumi": PackageShape.BLOCK,
    "hams": PackageShape.PACK,
    "sliced-cheeses": PackageShape.PACK,
    "smoked-salmons": PackageShape.VACUUM,
    "cooked-beetroots": PackageShape.VACUUM,
    "ice-cream-cones": PackageShape.CONE,
    "ice-cream-bars": PackageShape.POPSICLE,
    "water-ices": PackageShape.POPSICLE,
    "popsicles": PackageShape.POPSICLE,
    "ice-lollies": PackageShape.POPSICLE,
    "onions": PackageShape.NET,
    "potatoes": PackageShape.NET,
    "carrots": PackageShape.VEG,
    "cucumbers": PackageShape.VEG,
    "zucchinis": PackageShape.VEG,
    "courgettes": PackageShape.VEG,
    "leeks": PackageShape.VEG,
    "parsnips": PackageShape.VEG,
    "garlic": PackageShape.BULB,
    "garlics": PackageShape.BULB,
    "shallots": PackageShape.BULB,
    "fennels": PackageShape.BULB,
    "beetroots": PackageShape.BULB,
    "fresh-herbs": PackageShape.HERBPOT,
    "potted-herbs": PackageShape.HERBPOT,
    "bananas": PackageShape.BUNCH,
    "apples": PackageShape.FRUIT,
    "lemons": PackageShape.FRUIT,
    "avocados": PackageShape.FRUIT,
    "lettuces": PackageShape.HEAD,
    "cabbages": PackageShape.HEAD,
    "cauliflowers": PackageShape.HEAD,
    "salamis": PackageShape.SAUSAGE,
    "chorizos": PackageShape.SAUSAGE,
    "canned-tunas": PackageShape.FLATTIN,
    "canned-sardines": PackageShape.FLATTIN,
    "canned-mackerels": PackageShape.FLATTIN,
    "canned-anchovies": PackageShape.FLATTIN,
    "baking-powders": PackageShape.SACHET,
    "vanilla-sugars": PackageShape.SACHET,
    "dry-yeasts": PackageShape.SACHET,
    "dehydrated-soups": PackageShape.SACHET,
    "seasoning-mixes": PackageShape.SACHET,
    "dry-sauces": PackageShape.SACHET,
    "crisps": PackageShape.BAG,
    "flours": PackageShape.BAG,
    "rices": PackageShape.BAG,
    "sugars": PackageShape.BAG,
}


def _shape(payload: dict[str, Any]) -> PackageShape | None:
    categories = _english_categories(payload)
    usual = next((_CATEGORY_SHAPES[c] for c in reversed(categories) if c in _CATEGORY_SHAPES), None)
    shape = _packaging_shape(payload)
    # The packaging only says that it is a bottle, the category which kind.
    if shape == PackageShape.BOTTLE and usual in (
        PackageShape.WINE,
        PackageShape.BEER,
        PackageShape.SPARKLING,
        PackageShape.SPIRITS,
        PackageShape.DASHER,
    ):
        return usual
    if shape == PackageShape.BOTTLE and "sodas" in categories:
        return PackageShape.SODA_GLASS if _is_glass(payload) else PackageShape.SODA
    if shape == PackageShape.TIN and usual == PackageShape.FLATTIN:
        return usual
    if shape == PackageShape.FILMTRAY and usual == PackageShape.TRAY:
        return usual
    if shape == PackageShape.BAG and usual in (
        PackageShape.SACHET,
        PackageShape.VACUUM,
        PackageShape.SPAGHETTI,
    ):
        return usual
    if shape in (PackageShape.BOX, PackageShape.TIN) and usual == PackageShape.CAPSULES:
        return usual
    return shape or usual


def _is_glass(payload: dict[str, Any]) -> bool:
    return any(
        words & (_GLASS | {"glasflasche"}) for words in _tag_words(payload) + _part_words(payload)
    )


def _packaging_shape(payload: dict[str, Any]) -> PackageShape | None:
    tags = _tag_words(payload)
    # The tags describe one package together, each of the packagings stands for itself.
    if shape := _shape_from_words([frozenset[str]().union(*tags)]):
        return shape
    if shape := _shape_from_words(_part_words(payload)):
        return shape

    if any(words & _CONSERVED for words in tags) or any(
        category.startswith("canned-") for category in _english_categories(payload)
    ):
        return PackageShape.TIN
    return None


def _tag_words(payload: dict[str, Any]) -> list[frozenset[str]]:
    tags = [_words(tag) for tag in _strings(payload.get("packaging_tags"))]
    return [words for words in tags if not words & _PARTS]


def _part_words(payload: dict[str, Any]) -> list[frozenset[str]]:
    packagings = payload.get("packagings")
    parts: list[frozenset[str]] = []
    for part in cast(list[object], packagings) if isinstance(packagings, list) else []:
        if isinstance(part, dict):
            values = cast(dict[str, object], part)
            texts = _strings([values.get("shape"), values.get("material")])
            words = frozenset[str]().union(*map(_words, texts))
            if not words & _PARTS:
                parts.append(words)
    return parts


def _words(tag: str) -> frozenset[str]:
    """Without language, accents and plural: ``fr:boîtes-métal`` is ``boite``, ``metal``."""
    tag = _without_accents(re.sub(r"^[a-z]{2}:", "", tag[:200].casefold()))
    # In "jar with metal lid", only the jar matters.
    tag = re.split(r"\b(?:with|avec|mit)\b", tag)[0]
    words = re.findall(r"[a-z]+", tag)
    return frozenset(words) | {w[:-1] for w in words if w.endswith("s") and w != "glass"}


def _shape_from_words(parts: Iterable[frozenset[str]]) -> PackageShape | None:
    found: set[PackageShape] = set()
    for words in parts:
        shapes = {shape for shape, names in _SHAPE_WORDS if words & names}
        if "brick" in words and words & _CARDBOARD and not words & {"tetra", "composite"}:
            shapes = shapes - {PackageShape.CARTON} | {PackageShape.BOX}
        if "pot" in words and words & _GLASS:
            shapes = shapes - {PackageShape.TUB} | {PackageShape.JAR}
        if PackageShape.BOX in shapes and words & _METAL and not words & _CARDBOARD:
            shapes = shapes - {PackageShape.BOX} | {PackageShape.TIN}
        if PackageShape.TIN in shapes and words & {"drink", "beverage", "boisson", "getranke"}:
            shapes = shapes - {PackageShape.TIN} | {PackageShape.CAN}
        if words & {"egg", "oeuf", "eier"} and shapes & {PackageShape.BOX, PackageShape.FILMTRAY}:
            shapes = {PackageShape.TRAY}
        if {"bag", "in", "box"} <= words:
            shapes = shapes - {PackageShape.BAG, PackageShape.BOX} | {PackageShape.BAGINBOX}
        if {"six", "pack"} <= words:
            shapes = shapes | {PackageShape.SIXPACK}
        if {"sous", "vide"} <= words:
            shapes = shapes | {PackageShape.VACUUM}
        if (words & {"butcher", "boucher", "metzger"}) and (words & {"paper", "papier"}):
            shapes = shapes | {PackageShape.PARCEL}
        if (words & {"clip", "bail"}) and ("jar" in words):
            shapes = shapes - {PackageShape.JAR} | {PackageShape.CLIPJAR}
        found |= shapes
    return next((shape for shape, _ in _SHAPE_WORDS if shape in found), None)


def picture_url(payload: dict[str, Any]) -> str | None:
    """The small front picture, if it is where Open Food Facts keeps its pictures."""
    for field in ("image_front_small_url", "image_front_url"):
        url = payload.get(field)
        if isinstance(url, str) and _is_trusted(url):
            return url
    return None


def _is_trusted(url: str) -> bool:
    try:
        parsed = httpx2.URL(url)
    except httpx2.InvalidURL, ValueError:
        return False
    return (
        parsed.scheme == "https"
        and parsed.port is None
        and not parsed.userinfo
        and (parsed.host == "openfoodfacts.org" or parsed.host.endswith(".openfoodfacts.org"))
    )


# Asking the API.

# The limit is 15 per minute. The extra seconds allow for requests that arrive late.
REQUESTS = 15
# Of those, so that one household cannot use up all of them.
REQUESTS_OF_ONE = 10
PERIOD = 63.0
FIRST_DELAY = 10.0
LONGEST_DELAY = 3600.0

PICTURE_LIMIT = 2 * 1024 * 1024
PICTURE_SECONDS = 20.0
PICTURE_RETRY = 60.0


class Unavailable(Exception):
    """There is no answer now. This says nothing about the product."""


class Client:
    """Use the one instance below, because the limits apply to the whole process."""

    def __init__(
        self,
        transport: httpx2.BaseTransport | None = None,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self._http = httpx2.Client(
            transport=transport,
            timeout=httpx2.Timeout(5, connect=3),
            headers={"User-Agent": USER_AGENT},
            follow_redirects=False,
        )
        self._clock = clock
        self._lock = Lock()
        self._sent: deque[tuple[float, UUID]] = deque(maxlen=REQUESTS)
        self._failures = 0
        self._failed_at = -math.inf
        self._blocked_until = -math.inf
        self._picture_slots = BoundedSemaphore(2)
        self._picture_retry: dict[str, float] = {}

    def fetch(self, code: str, household_id: UUID) -> dict[str, Any] | None:
        """The record as it is upstream, or ``None`` if there is none.

        The household is only for sharing the limit. Open Food Facts is not told who asks.
        """
        started = self._take_turn(household_id)
        try:
            response = self._http.get(f"{API}/{code}", params={"fields": ",".join(FIELDS)})
        except httpx2.HTTPError as error:
            self._failed(started)
            raise Unavailable from error
        if response.status_code in (200, 404):
            try:
                answer = response.json()
            except ValueError, RecursionError:
                answer = None
            if isinstance(answer, dict):
                values = cast(dict[str, Any], answer)
                product = values.get("product")
                if response.status_code == 200 and isinstance(product, dict):
                    self._succeeded()
                    return cast(dict[str, Any], product)
                # A 404 without this comes from something else than the product database.
                if values.get("status") == 0:
                    self._succeeded()
                    return None
        self._failed(started, response.headers.get("Retry-After"))
        raise Unavailable

    def _take_turn(self, household_id: UUID) -> float:
        with self._lock:
            now = self._clock()
            if now < self._blocked_until:
                raise Unavailable
            recent = [asker for sent, asker in self._sent if now - sent < PERIOD]
            if len(recent) >= REQUESTS or recent.count(household_id) >= REQUESTS_OF_ONE:
                raise Unavailable
            self._sent.append((now, household_id))
            return now

    def _succeeded(self) -> None:
        with self._lock:
            self._failures = 0

    def _failed(self, started: float, retry_after: str | None = None) -> None:
        with self._lock:
            if started <= self._failed_at:
                return  # Sent before the last failure was known, so not a new one
            self._failed_at = self._clock()
            self._failures += 1
            delay = FIRST_DELAY * 2 ** min(self._failures - 1, 20)
            if retry_after and re.fullmatch(r"[0-9]{1,6}", retry_after):
                delay = max(delay, float(retry_after))
            self._blocked_until = self._failed_at + min(delay, LONGEST_DELAY)

    def fetch_picture(self, code: str, payload: dict[str, Any], folder: Path) -> Path | None:
        """The stored picture, fetched first if necessary. ``None`` if there is none now."""
        if stored := _stored_picture(code, folder):
            return stored
        url = picture_url(payload)
        if url is None or self._clock() < self._picture_retry.get(code, -math.inf):
            return None
        # Open Food Facts asks for pictures one at a time. Do not keep too many waiting.
        if not self._picture_slots.acquire(timeout=10):
            return None
        try:
            if stored := _stored_picture(code, folder):
                return stored
            if path := self._download_picture(code, url, folder):
                return path
        finally:
            self._picture_slots.release()
        with self._lock:
            now = self._clock()
            retry = {c: until for c, until in self._picture_retry.items() if until > now}
            self._picture_retry = retry | {code: now + PICTURE_RETRY}
        return None

    def _download_picture(self, code: str, url: str, folder: Path) -> Path | None:
        folder.mkdir(parents=True, exist_ok=True)
        deadline = self._clock() + PICTURE_SECONDS
        with NamedTemporaryFile(dir=folder, prefix=".download-", delete=False) as file:
            temporary = Path(file.name)
            try:
                with self._http.stream("GET", url) as response:
                    if response.status_code != 200:
                        return None
                    start, size = b"", 0
                    for chunk in response.iter_bytes():
                        size += len(chunk)
                        if size > PICTURE_LIMIT or self._clock() > deadline:
                            return None
                        if len(start) < 12:
                            start += chunk[:12]
                        file.write(chunk)
                file.close()
                suffix = _picture_suffix(start)
                if suffix is None:
                    return None
                path = folder / f"{code}{suffix}"
                os.replace(temporary, path)
                return path
            except httpx2.HTTPError:
                return None
            finally:
                # Windows cannot delete an open file.
                file.close()
                temporary.unlink(missing_ok=True)


def _picture_suffix(start: bytes) -> str | None:
    if start.startswith(b"\xff\xd8\xff"):
        return ".jpg"
    if start.startswith(b"\x89PNG\r\n\x1a\n"):
        return ".png"
    if start[:4] == b"RIFF" and start[8:12] == b"WEBP":
        return ".webp"
    return None


def _stored_picture(code: str, folder: Path) -> Path | None:
    paths = (folder / f"{code}{suffix}" for suffix in (".jpg", ".png", ".webp"))
    return next((path for path in paths if path.is_file()), None)


client = Client()

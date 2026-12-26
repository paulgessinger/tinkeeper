"""Matching the lines of receipts to products, see "Receipts" in ``docs/design.md``.

The phone reads the receipt; this decides which product a line probably is, and how sure that
is. In this order, the first that finds something wins: a remembered link, the household's own
products, the copy of Open Food Facts.

Receipts shorten words anywhere and write umlauts out (``GOESS.RADL.`` is "Gösser Radler"), so
lines and names are folded the same way, and each word of a line is looked for at the start of a
word. ``fold`` has to do what ``fold`` in ``server/importer/src/names.rs`` does, which made the
index of the copy.

The tables are used by ``receipt_store``; remembered links come in here as an argument.
"""

import re
import unicodedata
from collections.abc import Callable, Iterable, Mapping, Sequence
from dataclasses import dataclass
from enum import StrEnum
from uuid import UUID

from tinkeeper import offcopy
from tinkeeper.config import Settings
from tinkeeper.models import Product


class Level(StrEnum):
    """How sure a match is. Not a number: the scores of a search are no probabilities."""

    SURE = "sure"
    """A remembered link."""
    LIKELY = "likely"
    """Exactly one strong match among the household's products."""
    GUESS = "guess"
    """Several candidates, or only Open Food Facts."""
    UNKNOWN = "unknown"
    """Nothing found."""


@dataclass(frozen=True)
class Known:
    """A product of the household, as far as matching needs it."""

    product_id: UUID
    brand: str | None
    name: str
    parent_name: str


@dataclass(frozen=True)
class Found:
    """A product of the copy of Open Food Facts."""

    code: str
    brand: str | None
    name: str | None
    quantity: str | None


@dataclass(frozen=True)
class Candidate:
    product: Known | Found
    score: float
    """From 0 to 1: how much of the line it explains. Only to sort the household's products."""


@dataclass(frozen=True)
class Match:
    level: Level
    candidates: Sequence[Candidate]
    """Best first, at most ``CANDIDATES``."""


CANDIDATES = 3

STRONG = 0.8
"""Of the letters of a line, at least this part has to be found for a strong match."""
WEAK = 0.5
"""Less than that is not shown at all."""
ABBREVIATED = 0.7
"""What a word counts that is only found with letters left out (``MLCH``), not at the start."""

_UMLAUTS = str.maketrans({"ä": "ae", "ö": "oe", "ü": "ue", "ß": "ss", "ẞ": "ss"})
_COMBINING_DOTS = re.compile("([aou])\u0308")
_LETTERS = re.compile(r"[^\W\d_]+")
_LETTERS_AND_DIGITS = re.compile(r"[^\W_]+")

SearchCopy = Callable[[Sequence[str], int], Sequence[Found]]
"""Words and how many, as ``offcopy.search`` takes them."""


def fold(text: str) -> str:
    """Lower case, umlauts written out, other accents left out: "Gösser Crème" is "goesser
    creme"."""
    text = _COMBINING_DOTS.sub(r"\1e", unicodedata.normalize("NFD", text.lower()))
    text = unicodedata.normalize("NFC", text).translate(_UMLAUTS)
    decomposed = unicodedata.normalize("NFKD", text)
    return "".join(c for c in decomposed if not unicodedata.combining(c))


def words(text: str) -> list[str]:
    """The words of a line that are looked for. Numbers are left out: receipts write sizes and
    varieties in ways that rarely match the name (``SPAGH.NR5``, ``3,5%``)."""
    return _LETTERS.findall(fold(text))


def link_key(chain: str, line: str) -> str:
    """What a remembered link is found by: the chain and the line, folded, with numbers."""
    return " ".join([fold(chain), *_LETTERS_AND_DIGITS.findall(fold(line))])


def known(products: Iterable[Product]) -> list[Known]:
    return [
        Known(product.id, product.info.brand, product.display_name, product.parent.name)
        for product in products
    ]


def searching_copy(settings: Settings, weighed: bool = False) -> SearchCopy:
    def search(wanted: Sequence[str], limit: int) -> list[Found]:
        return [
            Found(row["code"], row["brands"], row["name"], row["quantity"])
            for row in offcopy.search(settings, wanted, limit, weighed)
        ]

    return search


def match(
    line: str,
    chain: str,
    products: Sequence[Known],
    links: Mapping[str, UUID],
    search_copy: SearchCopy | None = None,
) -> Match:
    """The products that a line of a receipt from ``chain`` could be."""
    linked = links.get(link_key(chain, line))
    for product in products:
        if product.product_id == linked:
            return Match(Level.SURE, [Candidate(product, 1.0)])

    wanted = words(line)
    if not wanted:
        return Match(Level.UNKNOWN, [])
    own = sorted(
        (Candidate(product, score) for product in products if (score := _score(wanted, product))),
        key=lambda candidate: -candidate.score,
    )
    strong = [candidate for candidate in own if candidate.score >= STRONG]
    if len(strong) == 1:
        return Match(Level.LIKELY, own[:CANDIDATES])

    candidates = own[:CANDIDATES]
    # What the household has bought before is more likely than anything new.
    if not strong and len(candidates) < CANDIDATES and search_copy:
        for found in search_copy(wanted, CANDIDATES - len(candidates)):
            candidates.append(Candidate(found, 0.0))
    return Match(Level.GUESS if candidates else Level.UNKNOWN, candidates)


def _score(wanted: Sequence[str], product: Known) -> float:
    """Letters of the line that are found in the product, as a part of all of them."""
    names = words(" ".join(filter(None, [product.brand, product.name, product.parent_name])))
    found = 0.0
    for word in wanted:
        if any(name.startswith(word) for name in names):
            found += len(word)
        elif any(_is_abbreviation(word, name) for name in names):
            found += len(word) * ABBREVIATED
    score = found / sum(len(word) for word in wanted)
    return score if score >= WEAK else 0.0


def _is_abbreviation(word: str, name: str) -> bool:
    """The same first letter, and the others in order: ``mlch`` is ``milch``."""
    if len(word) < 3 or not name.startswith(word[0]):
        return False
    rest = iter(name[1:])
    return all(letter in rest for letter in word[1:])

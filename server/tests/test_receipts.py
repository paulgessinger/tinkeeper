"""Matching lines of receipts. The lines are made up, in the way the chains print them."""

from collections.abc import Sequence
from uuid import uuid4

from tinkeeper.receipts import (
    Candidate,
    Found,
    Known,
    Level,
    fold,
    link_key,
    match,
    words,
)

BUTTER = Known(uuid4(), "Kerrygold", "Original Irische Butter", "Butter")
MILK = Known(uuid4(), "ja!", "H-Milch 3,5 %", "Milch")
LOW_FAT_MILK = Known(uuid4(), "ja!", "H-Milch 1,5 %", "Milch")
SPAGHETTI = Known(uuid4(), "Barilla", "No. 5", "Spaghetti")
PASSATA = Known(uuid4(), "REWE Bio", "Passierte Tomaten", "Passata")
APPLES = Known(uuid4(), None, "Äpfel", "Äpfel")
PRODUCTS = [BUTTER, MILK, LOW_FAT_MILK, SPAGHETTI, PASSATA, APPLES]

RADLER = Found("9000000000001", "Gösser", "Natur Radler", "0,5 l")


def no_copy(wanted: Sequence[str], limit: int) -> list[Found]:
    raise AssertionError("The copy is not needed here")


def products_of(candidates: Sequence[Candidate]) -> list[Known | Found]:
    return [candidate.product for candidate in candidates]


def test_folding() -> None:
    assert fold("GÖSSER Grieß") == "goesser griess"
    assert fold("Crème fraîche") == "creme fraiche"
    # Decomposed, as some sources write it.
    assert fold("Mu\u0308sli") == "muesli"
    assert words("GOESS.RADL.0,00") == ["goess", "radl"]
    assert words("JA! H-MILCH 3,5%") == ["ja", "h", "milch"]
    assert words("BARILLA SPAGH.NR5") == ["barilla", "spagh", "nr"]


def test_remembered_link_is_sure() -> None:
    links = {link_key("REWE", "KERRYGOLD BUTTER"): BUTTER.product_id}
    result = match("KERRYGOLD  BUTTER", "rewe", PRODUCTS, links, no_copy)
    assert result.level == Level.SURE
    assert products_of(result.candidates) == [BUTTER]


def test_link_keeps_numbers() -> None:
    """3,5 % and 1,5 % are two products."""
    assert link_key("REWE", "JA! H-MILCH 3,5%") != link_key("REWE", "JA! H-MILCH 1,5%")


def test_link_of_another_chain_or_a_deleted_product_does_not_count() -> None:
    links = {link_key("Lidl", "KERRYGOLD BUTTER"): BUTTER.product_id}
    assert match("KERRYGOLD BUTTER", "REWE", PRODUCTS, links).level == Level.LIKELY
    links = {link_key("REWE", "KERRYGOLD BUTTER"): uuid4()}
    assert match("KERRYGOLD BUTTER", "REWE", PRODUCTS, links).level == Level.LIKELY


def test_one_strong_match_among_own_products_is_likely() -> None:
    for line, product in [
        ("KERRYGOLD BUTTER", BUTTER),
        ("BARILLA SPAGH.NR5", SPAGHETTI),
        ("REWE BIO TOM.PASS.", PASSATA),
        ("AEPFEL", APPLES),
    ]:
        result = match(line, "REWE", PRODUCTS, {}, no_copy)
        assert result.level == Level.LIKELY, line
        assert products_of(result.candidates)[0] == product, line


def test_letters_left_out() -> None:
    """Some chains leave out vowels. That is never strong enough for "likely"."""

    def search(wanted: Sequence[str], limit: int) -> list[Found]:
        return [RADLER]

    result = match("KRRYGLD BTTR", "Lidl", PRODUCTS, {}, search)
    assert result.level == Level.GUESS
    assert products_of(result.candidates) == [BUTTER, RADLER]


def test_several_strong_matches_are_a_guess() -> None:
    """Numbers do not count for matching, so both kinds of milk fit."""
    result = match("JA! H-MILCH 3,5%", "REWE", PRODUCTS, {}, no_copy)
    assert result.level == Level.GUESS
    assert set(products_of(result.candidates)) == {MILK, LOW_FAT_MILK}


def test_copy_fills_up_the_candidates() -> None:
    asked: list[tuple[Sequence[str], int]] = []

    def search(wanted: Sequence[str], limit: int) -> list[Found]:
        asked.append((wanted, limit))
        return [RADLER]

    result = match("GOESS.RADL.0,00", "REWE", PRODUCTS, {}, search)
    assert result.level == Level.GUESS
    assert products_of(result.candidates) == [RADLER]
    assert asked == [(["goess", "radl"], 3)]


def test_nothing_found() -> None:
    def search(wanted: Sequence[str], limit: int) -> list[Found]:
        return []

    assert match("BANANE CHIQUITA", "REWE", PRODUCTS, {}, search).level == Level.UNKNOWN
    assert match("BANANE CHIQUITA", "REWE", PRODUCTS, {}).level == Level.UNKNOWN
    assert match("0,25", "REWE", PRODUCTS, {}).level == Level.UNKNOWN


def test_weak_matches_are_left_out() -> None:
    result = match("BUTTERMILCH", "REWE", [BUTTER], {})
    assert result.level == Level.UNKNOWN
    # One word is enough, if it is the whole line.
    assert products_of(match("BIO", "REWE", PRODUCTS, {}).candidates) == [PASSATA]

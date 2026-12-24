#!/usr/bin/env python3
"""Checks the texts of the iPhone app, and can turn them into resources for Android.

    texts.py check            problems in the catalogs, and texts in the code that are not in them
    texts.py android <res>    writes <res>/values/texts.xml and <res>/values-de/texts.xml

See "Texts" in docs/design.md. `just test-ios` runs the check.
"""

import json
import re
import sys
from collections.abc import Iterator
from pathlib import Path
from typing import Any, NamedTuple
from xml.sax.saxutils import escape

IOS = Path(__file__).resolve().parent
SOURCES = IOS / "Tinkeeper/Sources"
CATALOG = SOURCES / "Texts/Localizable.xcstrings"
INFO = SOURCES / "Texts/InfoPlist.xcstrings"
OPENAPI = IOS.parent / "api/openapi.json"
# The first one is the language of the keys that are missing elsewhere.
LANGUAGES = ("en", "de")
# What both languages have. Another language may need more, see the CLDR plural rules.
QUANTITIES = ("one", "other")

KEY = re.compile(r"[a-z][a-z0-9]*(_[a-z0-9]+)*")
PLACEHOLDER = re.compile(r"%(\d+)\$\((\w+)\)(lld|@)")

type Catalog = dict[str, Any]
# A plain text, or one for each quantity.
type Text = str | dict[str, str]


def load(path: Path) -> Catalog:
    return json.loads(path.read_text())


# The catalog


def text(entry: dict[str, Any], language: str) -> Text:
    """Raises a ValueError for anything that Android could not have as well."""
    localization = entry.get("localizations", {}).get(language)
    if localization is None:
        raise ValueError(f"has no {language}")

    def value(unit: dict[str, Any]) -> str:
        if set(unit) != {"stringUnit"} or unit["stringUnit"]["state"] != "translated":
            raise ValueError(f"is not finished in {language}")
        return unit["stringUnit"]["value"]

    if "variations" not in localization:
        return value(localization)
    if set(localization) != {"variations"} or set(localization["variations"]) != {"plural"}:
        raise ValueError(f"varies by something other than a number in {language}")
    plural = localization["variations"]["plural"]
    if set(plural) != set(QUANTITIES):
        raise ValueError(f"needs {' and '.join(QUANTITIES)} in {language}")
    return {quantity: value(plural[quantity]) for quantity in QUANTITIES}


def variants(value: Text) -> list[str]:
    return [value] if isinstance(value, str) else list(value.values())


def placeholders(value: str) -> list[tuple[str, str, str]]:
    """Number, name and type of each, in the order of the numbers."""
    if "%" in PLACEHOLDER.sub("", value):
        raise ValueError(f"has a % that is not like %1$(count)lld: {value}")
    found = sorted(PLACEHOLDER.findall(value))
    if [int(number) for number, _, _ in found] != list(range(1, len(found) + 1)):
        raise ValueError(f"does not number its placeholders from 1: {value}")
    return found


def entry_problem(key: str, entry: dict[str, Any]) -> str | None:
    if entry.get("extractionState") != "manual":
        return "is not managed by hand, so it has no symbol"
    try:
        texts = [text(entry, language) for language in LANGUAGES]
        found = {tuple(placeholders(v)) for value in texts for v in variants(value)}
    except ValueError as error:
        return str(error)
    if len(found) > 1:
        return "has different placeholders in its variants"
    if len({isinstance(value, dict) for value in texts}) > 1:
        return "has a plural in one language only"
    if isinstance(texts[0], dict) and (not min(found) or min(found)[0][2] != "lld"):
        return "has a plural, so its first placeholder has to be the number"
    return None


def symbol(key: str) -> str:
    """What Xcode calls it."""
    first, *rest = key.split("_")
    return first + "".join(word.capitalize() for word in rest)


def catalog_problems(catalog: Catalog, code: str | None = None) -> Iterator[str]:
    """`code` is searched for texts that are not used any more."""
    used = set(re.findall(r"\.(\w+)", code)) if code is not None else None
    for key, entry in catalog["strings"].items():
        if not KEY.fullmatch(key):
            yield f"{key} is not in lower case with underscores"
        if problem := entry_problem(key, entry):
            yield f"{key} {problem}"
        if used is not None and symbol(key) not in used:
            yield f"{key} is not used"


# Texts in the code


class Literal(NamedTuple):
    line: int
    # The code before it in the same line.
    before: str
    # Without what is inserted into it.
    value: str


TOKEN = re.compile(
    r'''//[^\n]*|/\*.*?\*/|(?<=[(\s])/(?![\s/*])(?:\\.|[^/\\\n])+/|#"[^\n]*?"#|"""|"''', re.DOTALL
)
# Previews and the code for examples come last in a file or in blocks of their own.
DEBUG = re.compile(r"^ *#if DEBUG\n.*?^ *#endif|^#Preview\b.*?^}", re.DOTALL | re.MULTILINE)


def literals(code: str) -> list[Literal]:
    """All string literals, also those inside of others. Raw strings are never texts here."""
    code = DEBUG.sub(lambda match: "\n" * match[0].count("\n"), code)
    found: list[Literal] = []

    def read(start: int, quote: str) -> int:
        """From after the opening quote to after the closing one."""
        value, at = "", start
        while not code.startswith(quote, at):
            if code.startswith("\\(", at):
                at = skip(at + 2)
            elif code.startswith("\\u{", at):
                character = code[at + 3 : code.index("}", at)]
                value += chr(int(character, 16))
                at += len(character) + 4
            elif code[at] == "\\":
                at += 2
            else:
                value += code[at]
                at += 1
        line = code.rfind("\n", 0, start) + 1
        before = code[line : start - len(quote)]
        found.append(Literal(code.count("\n", 0, start) + 1, before, value))
        return at + len(quote)

    def skip(at: int) -> int:
        """To after the bracket that closes what is inserted."""
        depth = 1
        while depth:
            if code[at] == '"':
                at = read(at + 1, '"')
                continue
            depth += {"(": 1, ")": -1}.get(code[at], 0)
            at += 1
        return at

    at = 0
    while match := TOKEN.search(code, at):
        at = match.end()
        if match[0] in ('"', '"""'):
            at = read(at, match[0])
    return sorted(found)


# Where even a word in lower case is a text: the first argument of a view, and what is named so.
SHOWN = re.compile(
    r"(\b(?!Art\b|AppStorage\b)[A-Z]\w*|\.(navigation|accessibility(?!Identifier))\w+|\.(alert|confirmationDialog))\($"
    r"|\b(title|saveTitle|prompt|label|text|hint|message|speech|notice|placeholder): $"
)
# Anything else is a text if it has several words, or one that starts like a sentence.
LIKE_A_TEXT = re.compile(r"[^\W\d_] [^\W\d_]|^\W*[A-ZÄÖÜ][a-zäöü]")
# Names, and what only developers or the language model of the phone see.
NOT_SHOWN = re.compile(
    r"\b(verbatim|debugDescription|forHTTPHeaderField|service|DispatchSerialQueue\(label|Guide\(description): $"
    r"|\b(Instructions|Prompt|fatalError|setValue)\($|\binfo\?\[$"
)
SQL = re.compile(r"\s*(SELECT|INSERT|UPDATE|DELETE|CREATE|ALTER|ORDER BY|WITH) ")


def code_problems(name: str, code: str) -> Iterator[str]:
    for literal in literals(code):
        if NOT_SHOWN.search(literal.before) or not re.search(r"[^\W\d_]", literal.value):
            continue
        if SQL.match(literal.value):
            continue
        if SHOWN.search(literal.before) or LIKE_A_TEXT.search(literal.value):
            yield f"{name}:{literal.line}: “{literal.value}” is not in the catalog"


def error_problems(openapi: dict[str, Any], code: str) -> Iterator[str]:
    """The server sends its messages in English only, so the app needs its own for each code."""
    for error in openapi["components"]["schemas"]["ErrorCode"]["enum"]:
        if f'"{error}"' not in code:
            yield f"TinkeeperAPI.swift has no text for the error {error}"


def check() -> list[str]:
    files = {path: path.read_text() for path in sorted(SOURCES.rglob("*.swift"))}
    problems = list(catalog_problems(load(CATALOG), "\n".join(files.values())))
    for key, entry in load(INFO)["strings"].items():
        if problem := entry_problem(key, entry):
            problems.append(f"{key} {problem}")
    for path, code in files.items():
        problems += code_problems(str(path.relative_to(IOS.parent)), code)
    errors = (SOURCES / "API/TinkeeperAPI.swift").read_text()
    return problems + list(error_problems(json.loads(OPENAPI.read_text()), errors))


# Android


def android_value(value: str) -> str:
    """%1$(count)lld is %1$d there, and %1$(product)@ is %1$s."""
    value = PLACEHOLDER.sub(lambda m: f"%{m[1]}${'d' if m[3] == 'lld' else 's'}", value)
    value = re.sub(r"""([\\'"])""", r"\\\1", value).replace("\n", r"\n")
    if value.startswith(("@", "?")):
        value = "\\" + value
    return escape(value)


def android(catalog: Catalog, language: str) -> str:
    lines = ['<?xml version="1.0" encoding="utf-8"?>']
    lines += ["<!-- Generated by ios/texts.py from the texts of the iPhone app. -->", "<resources>"]
    for key, entry in sorted(catalog["strings"].items()):
        value = text(entry, language)
        if isinstance(value, str):
            lines.append(f'    <string name="{key}">{android_value(value)}</string>')
            continue
        lines.append(f'    <plurals name="{key}">')
        for quantity, variant in value.items():
            lines.append(f'        <item quantity="{quantity}">{android_value(variant)}</item>')
        lines.append("    </plurals>")
    return "\n".join([*lines, "</resources>", ""])


def write_android(resources: Path) -> None:
    catalog = load(CATALOG)
    if problems := list(catalog_problems(catalog)):
        sys.exit("\n".join(problems))
    for language in LANGUAGES:
        folder = resources / ("values" if language == LANGUAGES[0] else f"values-{language}")
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "texts.xml").write_text(android(catalog, language))


if __name__ == "__main__":
    match sys.argv[1:]:
        case ["check"]:
            if problems := check():
                sys.exit("\n".join(problems))
        case ["android", resources]:
            write_android(Path(resources))
        case _:
            sys.exit(__doc__)

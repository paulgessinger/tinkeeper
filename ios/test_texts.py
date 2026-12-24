import unittest
from typing import Any
from xml.etree import ElementTree

import texts


def unit(value: str) -> dict[str, object]:
    return {"stringUnit": {"state": "translated", "value": value}}


def entry(en: texts.Text, de: texts.Text) -> dict[str, Any]:
    def localization(value: texts.Text) -> dict[str, object]:
        if isinstance(value, str):
            return unit(value)
        return {"variations": {"plural": {quantity: unit(v) for quantity, v in value.items()}}}

    localizations = {"en": localization(en), "de": localization(de)}
    return {"extractionState": "manual", "localizations": localizations}


ITEMS = entry(
    {"one": "%1$(count)lld item", "other": "%1$(count)lld items"},
    {"one": "%1$(count)lld Stück", "other": "%1$(count)lld Stück"},
)


class CatalogTests(unittest.TestCase):
    def test_good_ones(self) -> None:
        moved = entry("%1$(count)lld to %2$(place)@", "nach %2$(place)@: %1$(count)lld")
        for good in (ITEMS, moved, entry("Save", "Speichern")):
            self.assertIsNone(texts.entry_problem("key", good))

    def test_bad_ones(self) -> None:
        plural = {"one": "%1$(place)@", "other": "%1$(place)@"}
        bad = {
            "different placeholders": entry("%1$(count)lld", "%1$(number)lld"),
            "not like": entry("%lld items", "%lld Stück"),
            "from 1": entry("%2$(count)lld", "%2$(count)lld"),
            "one language": {
                **ITEMS,
                "localizations": ITEMS["localizations"] | {"de": unit("%1$(count)lld")},
            },
            "be the number": entry(plural, plural),
            "one and other": entry({"other": "%1$(count)lld"}, {"other": "%1$(count)lld"}),
            "has no de": {"extractionState": "manual", "localizations": {"en": unit("Save")}},
            "by hand": {"localizations": {"en": unit("Save"), "de": unit("Speichern")}},
        }
        for problem, wrong in bad.items():
            self.assertIn(problem, texts.entry_problem("key", wrong) or "")

    def test_names_and_use(self) -> None:
        catalog = {"strings": {"stock_put_in": entry("a", "b"), "Put in": entry("a", "b")}}
        self.assertEqual(
            list(texts.catalog_problems(catalog, "Text(.stockPutIn)")),
            ["Put in is not in lower case with underscores", "Put in is not used"],
        )


class CodeTests(unittest.TestCase):
    def found(self, code: str) -> list[str]:
        return [
            problem.split("“")[1].split("”")[0] for problem in texts.code_problems("A.swift", code)
        ]

    def test_finds_texts(self) -> None:
        self.assertEqual(self.found('Text("none")'), ["none"])
        self.assertEqual(self.found('.accessibilityLabel("mode")'), ["mode"])
        self.assertEqual(self.found('FieldRow(title: "size")'), ["size"])
        self.assertEqual(self.found('return "Not stored"'), ["Not stored"])
        self.assertEqual(self.found('let a = isOne ? "Save" : "xmark"'), ["Save"])
        self.assertEqual(self.found('return "\\(count) at home"'), [" at home"])
        self.assertEqual(self.found('"\\(isOne ? "One of" : "x") \\(name)"'), ["One of"])
        self.assertEqual(self.found('"""\n  Two lines\n  """'), ["\n  Two lines\n  "])

    def test_leaves_the_rest(self) -> None:
        for code in (
            '// Text("Save")',
            '/* "Save it" */',
            'Image(systemName: "plus")',
            'Button(.commonSave, systemImage: "checkmark")',
            'Text(verbatim: "Tinkeeper")',
            '@Guide(description: "The name on the label")',
            'Instructions("Copy the name")',
            'Text("\\(count)")',
            'Text("\\(name)\\u{00A0}\\(arrow)")',
            'let place = /"Two words"/',
            'try db.execute(sql: "DELETE FROM queue")',
            '#if DEBUG\nText("Save")\n#endif',
            '#Preview {\n    Text("Save")\n}',
        ):
            self.assertEqual(self.found(code), [], code)

    def test_errors(self) -> None:
        openapi = {"components": {"schemas": {"ErrorCode": {"enum": ["a", "b"]}}}}
        self.assertEqual(len(list(texts.error_problems(openapi, 'case "a": .x'))), 1)


class AndroidTests(unittest.TestCase):
    def test_values(self) -> None:
        self.assertEqual(texts.android_value("%1$(count)lld to %2$(place)@"), "%1$d to %2$s")
        self.assertEqual(texts.android_value("server's “A” & \\"), "server\\'s “A” &amp; \\\\")
        self.assertEqual(texts.android_value("?"), "\\?")

    def test_plurals(self) -> None:
        xml = texts.android({"strings": {"items": ITEMS}}, "de")
        plural = ElementTree.fromstring(xml.encode())[0]
        self.assertEqual((plural.tag, plural.get("name")), ("plurals", "items"))
        self.assertEqual(
            [(i.get("quantity"), i.text) for i in plural],
            [("one", "%1$d Stück"), ("other", "%1$d Stück")],
        )

    def test_everything_there_is(self) -> None:
        catalog = texts.load(texts.CATALOG)
        for language in texts.LANGUAGES:
            root = ElementTree.fromstring(texts.android(catalog, language).encode())
            self.assertEqual({child.get("name") for child in root}, set(catalog["strings"]))


if __name__ == "__main__":
    unittest.main()

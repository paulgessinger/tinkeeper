import Foundation
import Testing
@testable import Tinkeeper

@Suite struct WeightDraftTests {
    private func grams(_ text: String, _ unit: SizeUnit = .gram) -> Int? {
        var draft = WeightDraft()
        draft.text = text
        draft.unit = unit
        return draft.grams
    }

    /// Both separators are read everywhere, as in all fields for amounts.
    @Test func gramsAndKilograms() {
        #expect(grams("500") == 500)
        #expect(grams(" 480 ") == 480)
        #expect(grams("0.5", .kilogram) == 500)
        #expect(grams("0,5", .kilogram) == 500)
        #expect(grams("1,234", .kilogram) == 1234)
        #expect(grams("2", .kilogram) == 2000)
        // Not exact as a binary number.
        #expect(grams("1.001", .kilogram) == 1001)
        #expect(grams("1.000", .kilogram) == 1000)
        #expect(grams("100", .kilogram) == 100_000)
        #expect(grams("800", .kilogram) == nil, "It was meant to be grams")
    }

    /// "1,500 g" and "1.000 g" may have been meant as thousands.
    @Test(arguments: ["0", "-5", "much", "1,5", "1,500", "1.000", "2,000", "500.", "100001"])
    func whatIsNotAWeight(text: String) {
        var draft = WeightDraft()
        draft.text = text
        #expect(draft.grams == nil)
        #expect(draft.isInvalid)
        #expect(draft.note(count: 2).map { String(localized: $0) } == String(localized: .weightInvalid))
    }

    @Test func canStayEmpty() {
        #expect(WeightDraft().grams == nil)
        #expect(!WeightDraft().isInvalid)
        #expect(WeightDraft().note(count: 2) == nil)
    }

    @Test(arguments: [1, 480, 999, 1000, 1234, 100_000])
    func keepsWhatIsThere(weight: Int) {
        #expect(WeightDraft(weight).grams == weight)
        #expect(WeightDraft(weight).unit == .gram, "Another number typed over it is not a thousand times as much")
    }

    /// The separator of the phone's language is the one shown, and it is read again.
    @Test(arguments: [("en_US", "1.234"), ("de_DE", "1,234")])
    func separator(locale: String, expected: String) {
        let text = AmountField.format(1.234, locale: Locale(identifier: locale))
        #expect(text == expected)
        #expect(grams(text, .kilogram) == 1234)
    }

    @Test func severalItems() {
        #expect(WeightDraft(500).note(count: 1) == nil)
        #expect(WeightDraft(500).note(count: 2).map { String(localized: $0) } == "2 items of 500 g weigh 1 kg together.")
    }
}

@Suite struct WeighedParentTests {
    @Test func onlyProductsWithoutASize() throws {
        var parent = try ExampleAPI.load("parent", as: ParentDetail.self).parent
        parent.asksForWeight = true
        #expect(parent.asksForWeight(ofSize: nil))
        #expect(!parent.asksForWeight(ofSize: Size(value: 6, unit: .pieces)))
        parent.asksForWeight = false
        #expect(!parent.asksForWeight(ofSize: nil))
    }
}

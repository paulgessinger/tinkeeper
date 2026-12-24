import Testing
@testable import Tinkeeper

@Suite struct PackageFrontTests {
    private func lines(_ texts: (String, Double)...) -> [PrintedLine] {
        texts.enumerated().map { PrintedLine(text: $1.0, height: $1.1, top: Double($0) / 20, left: 0.1) }
    }

    @Test func tellsTheFrontFromTheBack() {
        let front = lines(("REWE", 0.05), ("Speisekartoffeln", 0.07), ("festkochend", 0.04), ("1,5 kg", 0.03))
        let back = lines(
            ("Zutaten: Kartoffeln, Salz", 0.012), ("Nährwertangaben je 100 g", 0.012), ("Energie 300 kJ", 0.012),
            ("Mindestens haltbar bis", 0.012))
        #expect(PackageFront.likeness(front) >= PackageFront.threshold)
        #expect(PackageFront.likeness(back) < 0)
        #expect(PackageFront.likeness([]) < 0)
    }

    @Test(arguments: [
        ("1,5 kg", 1500.0, "g"), ("NETTO 500g", 500, "g"), ("6 x 1,5 L", 9000, "ml"), ("33cl", 330, "ml"),
        ("e 250 ml", 250, "ml"),
    ])
    func size(text: String, value: Double, unit: String) {
        #expect(PackageFront.size(in: lines(("Milk", 0.1), (text, 0.02))) == .init(value: value, unit: unit))
    }

    @Test func servingsAndNutrientsAreNotTheSize() {
        #expect(PackageFront.size(in: lines(("Portion (62,5 g)", 0.03), ("500 g e", 0.02), ("100 g", 0.03))) == .init(value: 500, unit: "g"))
        #expect(PackageFront.size(in: lines(("20 g Protein", 0.02), ("400 g", 0.02))) == .init(value: 400, unit: "g"))
        #expect(PackageFront.size(in: lines(("Each 30 g serving contains", 0.02))) == nil)
        #expect(PackageFront.size(in: lines(("Pasta", 0.1))) == nil)
    }

    @Test func knownBrands() {
        let printed = lines(("ja! Natürlich", 0.05), ("Milch", 0.09))
        #expect(PackageFront.brand(in: printed, known: ["Milka", "Ja! Natürlich", "Oatly"]) == "Ja! Natürlich")
        #expect(PackageFront.brand(in: printed, known: ["Oatly"]) == nil)
    }

    @Test func spelledAsPrinted() {
        let printed = lines(("SPEISE-", 0.05), ("KARTOFFELN", 0.05))
        #expect(PackageText.checked("SPEISEKARTOFFELN", in: printed) == "Speisekartoffeln")
        #expect(PackageText.checked("SPEISEKARTOFELN", in: lines(("Speisekartoffeln", 0.05))) == "Speisekartoffeln")
        #expect(PackageText.checked("Penne Rigate", in: printed) == nil, "It is an example for the model")
    }
}

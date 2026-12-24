import Foundation
import Testing
@testable import Tinkeeper

@Suite struct ShopLabelTests {
    private let today = LocalDate("2026-12-24")!

    private func weight(_ lines: String..., barcode: String? = nil) -> Int? {
        ShopLabel(lines: lines, barcode: barcode).confirmedWeight
    }

    // MARK: Weight

    @Test func priceConfirmsTheWeight() {
        #expect(weight("Hinterschinken", "0,345 kg", "19,90 €/kg", "6,87 €") == 345)
        #expect(weight("Hinterschinken", "345 g", "19,90 €/kg", "6,87 €") == 345)
        #expect(weight("Hinterschinken", "0,345 kg", "19,90 €/kg", "6,97 €") == nil)
        #expect(weight("Hinterschinken", "0,345 kg") == nil)
    }

    @Test func barcodeConfirmsTheWeight() {
        // 345 grams, and 6.87.
        #expect(weight("0,345 kg", barcode: "2012345003454") == 345)
        #expect(weight("0,345 kg", "19,90 €/kg", barcode: "2012345006872") == 345)
        #expect(weight("0,346 kg", barcode: "2012345003454") == nil)
        // Only the ones of shops contain anything.
        #expect(weight("0,345 kg", barcode: "4012345003454") == nil)
    }

    @Test func swissPricesAreRounded() {
        #expect(weight("CHF/kg 22.00", "0.329 kg", "CHF 7.25") == 329)
        #expect(weight("22,00 €/kg", "0,329 kg", "7,25 €") == nil)
    }

    @Test func misreadLettersAmongDigits() {
        #expect(weight("O,345 kg", "19,9O €/kg", "6,87 €") == 345)
    }

    @Test func nutritionIsNoWeight() {
        #expect(weight("je 100 g", "Fett 12 g", "Salz 1,8 g", "Energie 450 kJ") == nil)
    }

    // MARK: Expiry date

    @Test func latestDateIsTheExpiryDate() {
        func expiry(_ lines: String...) -> String? { ShopLabel.expiry(in: lines, today: today)?.description }
        #expect(expiry("Verpackt am 24.12.26", "Zu verbrauchen bis 29.12.26") == "2026-12-29")
        #expect(expiry("24.12.2026 27.12.2026 29.12.2026") == "2026-12-29")
        #expect(expiry("23.12.26", "24.12.26") == "2026-12-24")
        #expect(expiry("29.12.26") == "2026-12-29")
        #expect(expiry("Verbrauchen bis 29 DEZ 26") == "2026-12-29")
        #expect(expiry("24.12.26") == nil, "The day it was packed, and the other was not read")
        #expect(expiry("23.12.26") == nil)
        #expect(expiry("29.12.46") == nil)
        #expect(ShopLabel.passedExpiry(in: ["18.12.26", "22.12.26"], today: today)?.description == "2026-12-22")
        #expect(ShopLabel.passedExpiry(in: ["22.12.26"], today: today) == nil)
    }

    // MARK: Several readings

    private let good = ["Schinken", "0,345 kg", "19,90 €/kg", "6,87 €", "24.12.26", "29.12.26"]

    @Test func twoReadingsHaveToAgree() {
        var vote = LabelVote()
        func add(_ lines: [String]) -> LabelVote.Found { vote.add(lines, barcode: "2012345006872", today: today) }
        #expect(add(good).weight == nil)
        #expect(add([]).weight == nil)
        let found = add(good)
        #expect(found.weight == 345)
        #expect(found.expiresOn?.description == "2026-12-29")
        #expect(found.text == good)
    }

    @Test func disagreeingReadingsAreNone() {
        var vote = LabelVote()
        // Different labels in view.
        let other = ["0,500 kg", "10,00 €/kg", "5,00 €"]
        for lines in [good, other] { #expect(vote.add(lines, barcode: "", today: today).weight == nil) }
        #expect(vote.add(other, barcode: "", today: today).weight == 500)
        for _ in 0..<3 { #expect(vote.add(good, barcode: "", today: today).weight == 500, "It stays") }
    }

    @Test func laterDateReplaces() {
        var vote = LabelVote()
        for _ in 0..<2 { _ = vote.add(["27.12.26"], barcode: "", today: today) }
        #expect(vote.found.expiresOn?.description == "2026-12-27")
        for _ in 0..<2 { _ = vote.add(["27.12.26", "29.12.26"], barcode: "", today: today) }
        #expect(vote.found.expiresOn?.description == "2026-12-29")
        for _ in 0..<3 { _ = vote.add(["27.12.26"], barcode: "", today: today) }
        #expect(vote.found.expiresOn?.description == "2026-12-29")
    }

    @Test func turnsThePictureUntilItHelps() {
        var vote = LabelVote(), seen: Set<LabelVote.Turn> = []
        for _ in 0..<6 {
            seen.insert(vote.turn)
            _ = vote.add(["Schinken"], barcode: "", today: today)
        }
        #expect(seen == [.none, .right, .left, .half])
        _ = vote.add([], barcode: "", today: today)
        #expect(vote.turn == .right)
        _ = vote.add(good, barcode: "", today: today)
        #expect(vote.turn == .right)
    }

    // MARK: Name

    @Test func onlyNamesOnTheLabel() {
        let text = ["Bio Filet", "de Poulet", "HINTERSCHINKEN GEKOCHT"]
        #expect(LabelName.checked("Bio Filet de Poulet", in: text) == "Bio Filet de Poulet")
        #expect(LabelName.checked("Hinterschinken  gekocht", in: text) == "Hinterschinken gekocht")
        #expect(LabelName.checked("HINTERSCHINKEN GEKOCHT", in: text) == "Hinterschinken gekocht")
        #expect(LabelName.checked("Le Gruyère", in: text) == nil)
        #expect(LabelName.checked("", in: text) == nil)
    }
}

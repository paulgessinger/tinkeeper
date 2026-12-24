import Foundation
import Testing
@testable import Tinkeeper

/// The other tests compare English sentences: the scheme sets the language. Here it is chosen for each text.
@Suite struct TextTests {
    private func german(_ text: LocalizedStringResource) -> String {
        var text = text
        text.locale = Locale(identifier: "de")
        return String(localized: text)
    }

    @Test func nobodyHasANameWithoutAServer() {
        #expect(StockText.byline("Demo", "10:00") == "Demo, 10:00")
        #expect(StockText.byline("", "10:00") == "10:00")
    }

    @Test func testsAreInEnglish() {
        #expect(String(localized: .stockPutIn) == "Put in")
        #expect(Locale.current.identifier == "en_US")
    }

    @Test func plurals() {
        #expect(String(localized: .scanItemsScanned(count: 1)) == "1 item scanned")
        #expect(String(localized: .scanItemsScanned(count: 0)) == "0 items scanned")
        #expect(german(.scanLeaveTitle(count: 1)) == "1 Eintrag ist nicht gespeichert")
        #expect(german(.scanLeaveTitle(count: 2)) == "2 Einträge sind nicht gespeichert")
    }

    /// The values stand in another order than in English.
    @Test func placeholders() {
        #expect(german(.eventMoved(count: 2, product: "Jam", location: "Keller")) == "2 Jam nach „Keller“ verschoben")
        #expect(german(.eventCorrected(product: "Jam", change: "−2")) == "Jam um −2 korrigiert")
    }

    @Test func weightsAndPieces() {
        #expect(german(.sizePieces(count: 1)) == "1 Stück")
        #expect(german(.sizePieces(count: 6)) == "6 Stück")
        #expect(german(.weightEach(weight: "500 g")) == "je 500 g")
        #expect(german(.eventWeighed(count: 1, product: "Kirschen", weight: "250 g")) == "Gewicht von 1 Kirschen auf 250 g geändert")
        #expect(german(.eventWeighedBack(count: 1, product: "Kirschen", weight: "250 g"))
            == "Gewicht von 1 Kirschen wieder auf 250 g geändert")
        #expect(german(.eventUnweighed(count: 1, product: "Kirschen")) == "Gewicht von 1 Kirschen entfernt")
        #expect(german(.eventUnweighedAgain(count: 1, product: "Kirschen")) == "Gewicht von 1 Kirschen wieder entfernt")
        #expect(german(.stockUncountedUnweighed(count: 1)).hasPrefix("1 Artikel zählt nicht"))
        #expect(german(.stockUncountedUnweighed(count: 2)).hasPrefix("2 Artikel zählen nicht"))
    }

    /// Names are never read as Markdown.
    @Test(arguments: ["en", "de"]) @MainActor func nameStandsOut(language: String) throws {
        var text = LocalizedStringResource.parentPartOf(parent: PartOfLabel.gap)
        text.locale = Locale(identifier: language)
        let sentence = PartOfLabel.sentence(parent: "Part *of* it", in: text)
        let run = try #require(sentence.runs.first { $0.swiftUI.foregroundColor == Theme.tint })
        #expect(String(sentence[run.range].characters) == "Part *of* it")
        #expect(String(sentence.characters) == (language == "en" ? "Part of Part *of* it" : "Gehört zu Part *of* it"))
    }

    @Test func errorsAreTranslatedByTheirCode() {
        let error = APIError.rejected(code: "not_enough_stock", message: "From the server")
        #expect(error.localizedDescription == "There are not that many left.")
        #expect(APIError.rejected(code: "new", message: "Why").localizedDescription == "This was refused: Why")
    }

    @Test func permissionTexts() throws {
        let path = try #require(Bundle.main.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: path))
        for key in ["NSCameraUsageDescription", "NSLocalNetworkUsageDescription"] {
            let text = german.localizedString(forKey: key, value: nil, table: "InfoPlist")
            #expect(text != key && text != Bundle.main.object(forInfoDictionaryKey: key) as? String)
        }
    }
}

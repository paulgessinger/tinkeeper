import Foundation
import Testing
@testable import Tinkeeper

/// The list of a receipt, against the example data. The receipt is made up.
@Suite struct ReceiptModelTests {
    /// Of this test alone.
    private let kept = ReceiptBarcodes(defaults: UserDefaults(suiteName: "ReceiptModelTests.\(UUID())")!)

    private func read() async throws -> ReceiptModel {
        let model = ReceiptModel(api: ExampleAPI(), kept: kept)
        await model.read(rows: ExampleReceipt.lines)
        try #require(model.phase == .read)
        return model
    }

    private func line(_ text: String, in model: ReceiptModel) throws -> ReceiptLineDetail {
        try #require(model.items.first { $0.text.hasPrefix(text) })
    }

    @Test func linesAreMatchedAtTheirLevels() async throws {
        let model = try await read()
        #expect(model.detail?.addsUp == true)
        let levels = Dictionary(uniqueKeysWithValues: model.items.map { ($0.text, $0.level) })
        #expect(levels["MONINI CLASSICO"] == .sure)
        #expect(levels["BARILLA SPAGH.NR5"] == .likely)
        #expect(levels["GOESS.RADL.0,00"] == .guess)
        #expect(levels["BANANE CHIQUITA"] == .unknown)
        #expect(model.ready.count == 4)
        #expect(model.toLookAt.map(\.text) == ["GOESS.RADL.0,00", "BANANE CHIQUITA", "COOP EIER"])
    }

    @Test func countingDownToNothingMovesALineToLookAt() async throws {
        let model = try await read()
        let barilla = try line("BARILLA", in: model)
        #expect(model.count(of: barilla) == 2)
        model.change(barilla, by: -1)
        #expect(model.count(of: barilla) == 1)
        model.change(barilla, by: -1)
        #expect(!model.ready.contains { $0.id == barilla.id })
        #expect(model.toLookAt.contains { $0.id == barilla.id })
    }

    @Test func puttingInTheReadyLinesLeavesTheOthers() async throws {
        let model = try await read()
        #expect(await model.putInReady())
        #expect(model.ready.isEmpty)
        #expect(model.done.count == 4)
        #expect(model.toLookAt.count == 3)
    }

    @Test func aBarcodeScannedForALineIsItsChoice() async throws {
        let model = try await read()
        let banana = try line("BANANE", in: model)
        let found = FoundProduct(code: "4011", info: ProductInfo(name: "Bananen"), suggestedParent: nil)
        model.scanned([banana.id: found])
        let shown = try #require(model.line(banana.id))
        #expect(shown.candidates.first?.found == found)
        #expect(shown.level == .sure)
        #expect(model.toLookAt.contains { $0.id == banana.id }, "It is sorted out on the line's page")
    }

    @Test func theScannerKnowsWhatWasScannedBefore() async throws {
        let model = try await read()
        let banana = try line("BANANE", in: model)
        model.scanned([banana.id: FoundProduct(code: "4011", info: ProductInfo(), suggestedParent: nil)])
        let receipt = try #require(model.scanning())
        #expect(!receipt.openLines.contains { $0.id == banana.id })
        #expect(receipt.found[banana.id]?.code == "4011")
    }

    /// After another line with the same package was put in, its barcode is no longer new.
    @Test func aBarcodeThatBecameAProductsIsNotNewAnyMore() async throws {
        let model = try await read()
        let banana = try line("BANANE", in: model)
        let oil = try #require(model.product(of: try line("MONINI", in: model)))
        let code = try #require(oil.barcodes.first?.code)
        model.scanned([banana.id: FoundProduct(code: code, info: ProductInfo(), suggestedParent: nil)])
        #expect(model.line(banana.id)?.candidates.first?.found == nil)
        #expect(model.scanning()?.found[banana.id] == nil)
    }

    /// A parent product named on a line's page is created where the line is put in, and only once.
    @Test func aNewParentGetsTheLocationItIsPutIn() async {
        let api = FakeAPI()
        let model = ReceiptModel(api: api, kept: kept)
        let parent = ParentRef(id: UUID(), name: "Passata")
        let pantry = UUID()
        #expect(await model.createParent(parent, for: ProductInfo(), at: pantry))
        #expect(await model.createParent(parent, for: ProductInfo(), at: pantry))
        #expect(api.parentRequests.map(\.defaultLocationId) == [pantry])
    }

    @Test func barcodesScannedForLinesStayWhenTheReceiptIsClosed() async throws {
        let model = try await read()
        let banana = try line("BANANE", in: model)
        model.scanned([banana.id: FoundProduct(code: "4011", info: ProductInfo(), suggestedParent: nil)])
        let again = ReceiptModel(api: ExampleAPI(), kept: kept)
        await again.loadOpenReceipts()
        await again.open(try #require(again.openReceipts.first { $0.id == model.detail?.id }))
        #expect(again.line(banana.id)?.candidates.first?.found?.code == "4011")
        #expect(again.scanning()?.found[banana.id]?.code == "4011")
    }

    @Test func anUnfinishedReceiptCanBeOpenedAgain() async throws {
        let read = try await read()
        let again = ReceiptModel(api: ExampleAPI(), kept: kept)
        await again.loadOpenReceipts()
        let summary = try #require(again.openReceipts.first { $0.id == read.detail?.id })
        #expect(summary.openCount == 7)
        await again.open(summary)
        #expect(again.phase == .read)
        #expect(again.items.map(\.id) == read.items.map(\.id))
        #expect(!again.locations.isEmpty)
    }

    @Test func notFoodCanBeTakenBack() async throws {
        let model = try await read()
        let eggs = try line("COOP EIER", in: model)
        #expect(await model.setNotFood(true, eggs))
        #expect(model.notFood.map(\.id) == [eggs.id])
        #expect(!model.toLookAt.contains { $0.id == eggs.id })
        #expect(await model.setNotFood(false, eggs))
        #expect(model.notFood.isEmpty)
    }

    @Test func addingByHandWithTheMarkPutsTheLineIn() async throws {
        let api = ExampleAPI()
        let model = ReceiptModel(api: api)
        await model.read(rows: ExampleReceipt.lines)
        let banana = try line("BANANE", in: model)
        let mark = try #require(model.mark(of: banana))
        #expect(mark.price(of: 2)?.value == 2.46 / 2)
        let product = try #require(try await api.products().parents.first?.products.first)
        let location = try #require(try await api.stock().locations.first)
        _ = try await api.send(.add(
            id: UUID(), productId: product.id, locationId: location.id, expiresOn: nil, count: 2, receipt: mark))
        await model.reload()
        #expect(model.done.contains { $0.id == banana.id })
        #expect(!model.toLookAt.contains { $0.id == banana.id })
    }

    @Test func aCandidateFromOpenFoodFactsIsPutInAsANewProduct() async throws {
        let model = try await read()
        let radler = try line("GOESS", in: model)
        let found = try #require(radler.candidates.compactMap(\.found).first)
        let parent = try #require(model.parents.values.first)
        let location = try #require(model.locations.first)
        #expect(await model.putIn(radler, new: found, in: parent.id, location: location.id, count: 6))
        let done = try #require(model.line(radler.id))
        #expect(done.state == .putIn)
        #expect(done.candidates.first?.found?.code == found.code)
    }

    @Test func textsForTheForm() {
        #expect(ReceiptText.name(of: "BANANE CHIQUITA") == "Banane Chiquita")
        #expect(ReceiptText.name(of: "GOESS.RADL. 0,00") == "Goess Radl")
        #expect(ReceiptText.name(of: "RAUCH APPLE JUICE 1L") == "Rauch Apple Juice 1l")
        #expect(ReceiptText.name(of: "COLA 0.5L") == "Cola 0.5l", "Dots between digits stay")
        #expect(ReceiptText.query(of: "GOESS.RADL.0,00") == "goess radl")
        #expect(ReceiptText.each(639, count: 6) == 107)
    }

    @Test func nothingReadIsAFailure() async {
        let model = ReceiptModel(api: ExampleAPI())
        await model.read(rows: ["R E W E", "Datum: 21.12.2026"])
        guard case .failed = model.phase else { Issue.record("read \(model.phase)"); return }
    }
}

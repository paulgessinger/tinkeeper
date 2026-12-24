import Foundation
import Testing
@testable import Tinkeeper

/// The list of a receipt, against the example data. The receipt is made up.
@Suite struct ReceiptModelTests {
    private func read() async throws -> ReceiptModel {
        let model = ReceiptModel(api: ExampleAPI())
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

    @Test func notFoodCanBeTakenBack() async throws {
        let model = try await read()
        let eggs = try line("COOP EIER", in: model)
        #expect(await model.setNotFood(true, eggs))
        #expect(model.notFood.map(\.id) == [eggs.id])
        #expect(!model.toLookAt.contains { $0.id == eggs.id })
        #expect(await model.setNotFood(false, eggs))
        #expect(model.notFood.isEmpty)
    }

    @Test func aLineSettledByHandIsDone() async throws {
        let model = try await read()
        let banana = try line("BANANE", in: model)
        model.settled(banana, as: "Bananas")
        #expect(model.done.contains { $0.id == banana.id })
        #expect(!model.toLookAt.contains { $0.id == banana.id })
    }

    @Test func textsForTheForm() {
        #expect(ReceiptText.name(of: "BANANE CHIQUITA") == "Banane Chiquita")
        #expect(ReceiptText.query(of: "GOESS.RADL.0,00") == "goess radl")
        #expect(ReceiptText.each(639, count: 6) == 107)
    }

    @Test func nothingReadIsAFailure() async {
        let model = ReceiptModel(api: ExampleAPI())
        await model.read(rows: ["R E W E", "Datum: 21.12.2026"])
        guard case .failed = model.phase else { Issue.record("read \(model.phase)"); return }
    }
}

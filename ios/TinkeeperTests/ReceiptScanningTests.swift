import Foundation
import Testing
@testable import Tinkeeper

/// Scanning the packages of a receipt ticks off its lines, and nothing is counted twice. The receipt is made up.
@Suite struct ReceiptScanningTests {
    private let api = FakeAPI()

    private func line(_ text: String, amount: Int, count: Int = 1, level: MatchLevel, _ products: Product...)
        -> ReceiptLineDetail {
        var line = ReceiptLineDetail(
            id: UUID(), kind: .item, text: text, amount: amount, count: count, countFromDeposit: false, unitPrice: nil,
            grams: nil, deposit: 0, discount: 0, candidates: products.map { ReceiptCandidate(product: $0) })
        line.level = level
        return line
    }

    private func session(_ lines: ReceiptLineDetail...) -> ScanSession {
        let detail = ReceiptDetail(
            id: UUID(), chain: .rewe, date: nil, time: nil, number: nil, currency: .euro, total: nil, alreadyRead: false,
            addsUp: nil, lines: lines)
        return ScanSession(api: api, receipt: ReceiptScanning(detail))
    }

    private func scan(_ code: String, in session: ScanSession) async {
        session.scanned(code)
        await session.idle()
    }

    private var adds: [(count: Int, receipt: ReceiptMark?)] {
        api.sent.compactMap { if case let .add(_, _, _, _, _, count, receipt) = $0 { (count, receipt) } else { nil } }
    }

    @Test func aScanPutsInTheCountOfItsLine() async throws {
        let radler = api.addProduct("Radler", code: "1", itemsPerScan: 4)
        let beer = line("GOESS.RADL.0,00", amount: 639, count: 6, level: .likely, radler)
        let session = session(beer)
        #expect(session.mode == .putIn)
        await scan("1", in: session)
        let add = try #require(adds.first)
        #expect(add.count == 6, "The line's count wins over the four of a pack")
        #expect(add.receipt?.lineId == beer.id)
        #expect(add.receipt?.price(of: 6)?.value == 6.39 / 6)
        #expect(session.rows[0].phase == .counting)
    }

    @Test func aFurtherScanAddsNothingByItself() async throws {
        let radler = api.addProduct("Radler", code: "1")
        let session = session(line("GOESS.RADL.0,00", amount: 639, count: 6, level: .sure, radler))
        await scan("1", in: session)
        await scan("1", in: session)
        #expect(adds.map(\.count) == [6])
        let again = session.rows[0]
        #expect(again.phase == .fromReceipt)
        #expect(again.receiptCount == 6)

        session.countBesidesReceipt(again)
        await session.idle()
        #expect(adds.map(\.count) == [6, 1])
        #expect(adds[1].receipt == nil)
    }

    @Test func aScanWithoutALineWaitsForAnAnswer() async throws {
        let oil = api.addProduct("Oil", code: "1")
        let tin = api.addProduct("Tin", code: "2")
        let tins = line("AROY-D COCONUT", amount: 149, level: .likely, tin)
        let session = session(tins)
        await scan("1", in: session)
        let row = session.rows[0]
        #expect(row.phase == .whichLine)
        #expect(api.sent.isEmpty, "Nothing goes into the stock before it is answered")

        // The camera goes on meanwhile.
        await scan("2", in: session)
        #expect(adds.map(\.receipt?.lineId) == [tins.id])

        let other = line("MONINI CLASSICO", amount: 899, level: .guess)
        let withTwo = self.session(other)
        await scan("1", in: withTwo)
        withTwo.choose(other, for: withTwo.rows[0])
        await withTwo.idle()
        #expect(adds.last?.receipt?.lineId == other.id)
        #expect(api.count(of: oil) == 1)
    }

    @Test func notOnTheReceiptIsCountedAsUsual() async {
        let oil = api.addProduct("Oil", code: "1")
        let session = session(line("MONINI CLASSICO", amount: 899, level: .guess))
        await scan("1", in: session)
        session.countBesidesReceipt(session.rows[0])
        await session.idle()
        #expect(adds.map(\.count) == [1])
        #expect(adds[0].receipt == nil)
        #expect(api.count(of: oil) == 1)
    }

    @Test func theBestLineIsTicked() async {
        let eggs = api.addProduct("Eggs", code: "1")
        let guess = line("COOP EIER", amount: 329, level: .guess, eggs)
        let sure = line("EIER BIO", amount: 399, level: .sure, eggs)
        let first = line("EIER M", amount: 249, level: .guess, eggs)
        let session = session(guess, sure, first)
        await scan("1", in: session)
        await scan("1", in: session)
        #expect(adds.map(\.receipt?.lineId).count == 1)
        #expect(adds[0].receipt?.lineId == sure.id)
        #expect(session.receipt?.openLines.map(\.id) == [guess.id, first.id])
    }

    @Test func undoingOpensTheLineAgain() async {
        let radler = api.addProduct("Radler", code: "1")
        let beer = line("GOESS.RADL.0,00", amount: 639, count: 6, level: .sure, radler)
        let session = session(beer)
        await scan("1", in: session)
        session.undoLast()
        await session.idle()
        #expect(api.count(of: radler) == 0)
        #expect(session.receipt?.openLines.map(\.id) == [beer.id])
        await scan("1", in: session)
        #expect(adds.last?.receipt?.lineId == beer.id)
        #expect(api.count(of: radler) == 6)
    }
}

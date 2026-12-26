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

    private func session(_ lines: ReceiptLineDetail..., counts: [UUID: Int] = [:]) -> ScanSession {
        let detail = ReceiptDetail(
            id: UUID(), chain: .rewe, date: nil, time: nil, number: nil, currency: .euro, total: nil, alreadyRead: false,
            addsUp: nil, lines: lines)
        return ScanSession(api: api, receipt: ReceiptScanning(detail, count: { counts[$0.id] ?? $0.count }))
    }

    private var weights: [Int?] {
        api.sent.compactMap { if case let .add(_, _, _, _, weight, _, _, _) = $0 { weight } else { nil } }
    }

    private func scan(_ code: String, in session: ScanSession) async {
        session.scanned(code)
        await session.idle()
    }

    private var adds: [(count: Int, receipt: ReceiptMark?)] {
        api.sent.compactMap { if case let .add(_, _, _, _, _, _, count, receipt) = $0 { (count, receipt) } else { nil } }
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

    @Test func theSameTextTwiceIsTwoLines() async {
        let milk = api.addProduct("Milk", code: "1")
        let first = line("MILCH 3,5%", amount: 109, level: .sure, milk)
        let second = line("MILCH 3,5%", amount: 109, level: .sure, milk)
        let other = line("MILCH BIO", amount: 139, level: .guess, milk)
        let session = session(first, other, second)
        await scan("1", in: session)
        await scan("1", in: session)
        #expect(adds.map(\.receipt?.lineId) == [first.id, second.id])
        await scan("1", in: session)
        #expect(adds.count == 2, "A different, weaker line is not ticked by a further scan")
        #expect(session.rows[0].phase == .fromReceipt)
        #expect(session.rows[0].receiptCount == 2)
        #expect(session.receipt?.openLines.map(\.id) == [other.id])
    }

    @Test func aTickWithoutAnAddIsTakenBack() async {
        let radler = api.addProduct("Radler", code: "1")
        let beer = line("GOESS.RADL.0,00", amount: 639, count: 6, level: .sure, radler)
        let session = session(beer)
        api.failures[.parent] = [.rejected("not_found")]
        await scan("1", in: session)
        session.remove(session.rows[0])
        #expect(session.receipt?.openLines.map(\.id) == [beer.id])

        api.failures[.send] = [.rejected("invalid_request")]
        await scan("1", in: session)
        session.remove(session.rows[0])
        #expect(session.receipt?.openLines.map(\.id) == [beer.id])

        await scan("1", in: session)
        #expect(api.count(of: radler) == 6)
        #expect(api.doneLines[beer.id] != nil)
    }

    @Test func aLineDoneElsewhereStaysTicked() async {
        let radler = api.addProduct("Radler", code: "1")
        let beer = line("GOESS.RADL.0,00", amount: 639, count: 6, level: .sure, radler)
        let session = session(beer)
        api.failures[.send] = [.rejected("line_done")]
        await scan("1", in: session)
        session.remove(session.rows[0])
        #expect(session.receipt?.openLines.isEmpty == true)
        await scan("1", in: session)
        #expect(session.rows[0].phase == .fromReceipt)
    }

    /// Somebody else put the line in while the scanner was open. Sent again, the package is not on the receipt.
    @Test func aLineDoneElsewhereIsSentAgainWithoutIt() async throws {
        let radler = api.addProduct("Radler", code: "1")
        let beer = line("GOESS.RADL.0,00", amount: 639, count: 6, level: .sure, radler)
        let session = session(beer)
        api.failures[.send] = [.rejected("line_done")]
        await scan("1", in: session)
        session.sendAgain(session.rows[0])
        await session.idle()
        #expect(adds.last?.receipt == nil)
        #expect(api.count(of: radler) == 1)
        #expect(session.rows[0].hasFailed == false)
    }

    @Test func aLineDoneElsewhereGivesWayToTheNextWithTheSameText() async throws {
        let milk = api.addProduct("Milch", code: "1")
        let first = line("VOLLMILCH", amount: 109, level: .sure, milk)
        let second = line("VOLLMILCH", amount: 109, level: .sure, milk)
        let session = session(first, second)
        api.failures[.send] = [.rejected("line_done")]
        await scan("1", in: session)
        session.sendAgain(session.rows[0])
        await session.idle()
        #expect(adds.last?.receipt?.lineId == second.id)
        #expect(session.receipt?.openLines.isEmpty == true)
    }

    @Test func undoingARemovalTicksTheLineAgain() async {
        let radler = api.addProduct("Radler", code: "1")
        let beer = line("GOESS.RADL.0,00", amount: 639, count: 6, level: .sure, radler)
        let session = session(beer)
        await scan("1", in: session)
        session.discard(session.rows[0])
        await session.idle()
        #expect(api.doneLines[beer.id] == nil)
        #expect(session.receipt?.openLines.map(\.id) == [beer.id])

        session.undoLast()
        await session.idle()
        #expect(api.count(of: radler) == 6)
        #expect(adds.last?.receipt?.lineId == beer.id)
        #expect(api.doneLines[beer.id] != nil)
        #expect(session.receipt?.openLines.isEmpty == true)
    }

    @Test func discardingWhatWasChangedOpensTheLine() async {
        let radler = api.addProduct("Radler", code: "1")
        let beer = line("GOESS.RADL.0,00", amount: 639, count: 6, level: .sure, radler)
        let session = session(beer)
        await scan("1", in: session)
        session.changeCount(of: session.rows[0], by: -1)
        await session.idle()
        #expect(api.count(of: radler) == 5)
        session.discard(session.rows[0])
        await session.idle()
        #expect(api.count(of: radler) == 0)
        #expect(api.doneLines[beer.id] == nil, "App and server agree that the line is open")
        #expect(session.receipt?.openLines.map(\.id) == [beer.id])
        await scan("1", in: session)
        #expect(api.count(of: radler) == 6)
        #expect(session.rows[0].failure == nil)
    }

    @Test func furtherScansShareOneRow() async {
        let radler = api.addProduct("Radler", code: "1", itemsPerScan: 6)
        let oil = api.addProduct("Oil", code: "2")
        let beer = line("GOESS.RADL.0,00", amount: 639, count: 6, level: .sure, radler)
        let monini = line("MONINI CLASSICO", amount: 899, level: .guess)
        let session = session(beer, monini)
        await scan("1", in: session)
        await scan("1", in: session)
        await scan("1", in: session)
        #expect(session.rows.filter { $0.phase == .fromReceipt }.count == 1)

        await scan("2", in: session)
        await scan("2", in: session)
        let questions = session.rows.filter { $0.phase == .whichLine }
        #expect(questions.count == 1)
        #expect(questions.first?.scans == 2)
        session.choose(monini, for: questions[0])
        await session.idle()
        #expect(session.rows.allSatisfy { $0.phase != .whichLine })
        #expect(api.count(of: oil) == 1, "The line's count")
    }

    @Test func oneMoreIsOne() async {
        let radler = api.addProduct("Radler", code: "1", itemsPerScan: 4)
        let session = session(line("GOESS.RADL.0,00", amount: 639, count: 6, level: .sure, radler))
        await scan("1", in: session)
        await scan("1", in: session)
        session.countBesidesReceipt(session.rows[0])
        await session.idle()
        #expect(adds.map(\.count) == [6, 1])
    }

    @Test func notOnTheReceiptHoldsForTheProduct() async {
        let oil = api.addProduct("Oil", code: "1")
        let session = session(line("MONINI CLASSICO", amount: 899, level: .guess))
        await scan("1", in: session)
        session.countBesidesReceipt(session.rows[0])
        await session.idle()
        await scan("1", in: session)
        #expect(session.rows.allSatisfy { $0.phase != .whichLine })
        #expect(api.count(of: oil) == 2)
    }

    @Test func linesDoneBeforeAreKnown() async {
        let radler = api.addProduct("Radler", code: "1")
        var beer = line("GOESS.RADL.0,00", amount: 639, count: 6, level: .sure, radler)
        beer.state = .putIn
        beer.productId = radler.id
        let session = session(beer)
        await scan("1", in: session)
        #expect(session.rows[0].phase == .fromReceipt)
        #expect(session.rows[0].receiptCount == 6)
        #expect(api.sent.isEmpty)
    }

    @Test func aCountChangedInTheListCounts() async {
        let radler = api.addProduct("Radler", code: "1")
        let beer = line("GOESS.RADL.0,00", amount: 639, count: 6, level: .sure, radler)
        let session = session(beer, counts: [beer.id: 4])
        await scan("1", in: session)
        #expect(adds.map(\.count) == [4])
    }

    @Test func aWeighedLineBringsItsWeight() async {
        let bananas = api.addProduct("Bananas", code: "1", asksForWeight: true)
        var line = line("BANANE CHIQUITA", amount: 210, level: .sure, bananas)
        line.grams = 1236
        let session = session(line)
        await scan("1", in: session)
        #expect(weights == [1236])
        #expect(session.rows[0].wantsWeight == false)
    }

    private func found(_ code: String) -> ReceiptCandidate {
        ReceiptCandidate(found: FoundProduct(code: code, info: ProductInfo(name: "Radler"), suggestedParent: nil))
    }

    @Test func aNewBarcodeGoesToItsLine() async throws {
        api.unknown("9", .found, info: ProductInfo(name: "Radler"))
        var beer = line("GOESS.RADL.0,00", amount: 639, count: 6, level: .guess)
        beer.candidates = [found("8"), found("9")]
        let session = session(beer)
        await scan("9", in: session)
        await scan("9", in: session)
        #expect(session.rows.count == 1)
        #expect(session.rows[0].phase == .forLine)
        #expect(api.inboxRequests.isEmpty, "It is sorted out on the receipt, not in the inbox")
        #expect(session.receipt?.found[beer.id]?.code == "9")
        #expect(session.receipt?.openLines.isEmpty == true)

        session.remove(session.rows[0])
        #expect(session.receipt?.found.isEmpty == true)
        #expect(session.receipt?.openLines.map(\.id) == [beer.id])
    }

    @Test func aNewBarcodeWithoutALineAsks() async throws {
        api.unknown("9", .notFound)
        let banana = line("BANANE CHIQUITA", amount: 210, level: .unknown)
        let session = session(banana)
        await scan("9", in: session)
        await scan("9", in: session)
        let questions = session.rows.filter { $0.phase == .whichLine }
        #expect(questions.count == 1)
        #expect(api.inboxRequests.isEmpty)
        session.choose(banana, for: questions[0])
        #expect(session.rows[0].phase == .forLine)
        #expect(session.receipt?.found[banana.id]?.code == "9")
    }

    @Test func aNewBarcodeNotOnTheReceiptGoesToTheInbox() async throws {
        api.unknown("9", .notFound)
        let session = session(line("BANANE CHIQUITA", amount: 210, level: .unknown))
        await scan("9", in: session)
        session.countBesidesReceipt(session.rows[0])
        await session.idle()
        #expect(api.inboxRequests.count == 1)
        await scan("9", in: session)
        #expect(api.inboxRequests.count == 2, "No question again")
        #expect(session.rows.allSatisfy { $0.phase != .whichLine })
    }

    @Test func aBarcodeScannedBeforeKeepsItsLine() async throws {
        api.unknown("9", .notFound)
        let banana = line("BANANE CHIQUITA", amount: 210, level: .unknown)
        let other = line("BANANE BIO", amount: 250, level: .unknown)
        let detail = ReceiptDetail(
            id: UUID(), chain: .rewe, date: nil, time: nil, number: nil, currency: .euro, total: nil, alreadyRead: false,
            addsUp: nil, lines: [banana, other])
        let found = FoundProduct(code: "9", info: ProductInfo(), suggestedParent: nil)
        let session = ScanSession(api: api, receipt: ReceiptScanning(detail, found: [banana.id: found]))
        #expect(session.receipt?.openLines.map(\.id) == [other.id])
        await scan("9", in: session)
        #expect(session.rows[0].phase == .forLine, "No question: it has its line")
        #expect(session.rows[0].newLine?.id == banana.id)
        session.remove(session.rows[0])
        #expect(session.receipt?.found[banana.id] == found, "Only what this scanner gave is taken back")
    }

    @Test func aNewBarcodeTakesTheNextLineWithTheSameText() async throws {
        api.unknown("9", .notFound)
        let first = line("VOLLMILCH 3,5%", amount: 109, level: .unknown)
        let other = line("ROTKOHL GLAS", amount: 129, level: .unknown)
        let second = line("VOLLMILCH 3,5%", amount: 109, level: .unknown)
        let session = session(first, other, second)
        await scan("9", in: session)
        session.choose(first, for: session.rows[0])
        await scan("9", in: session)
        #expect(session.rows[0].phase == .forLine)
        #expect(session.rows[0].newLine?.id == second.id)
        await scan("9", in: session)
        #expect(session.rows.count == 2, "Once no such line is left, further scans join a row")
        #expect(session.receipt?.openLines.map(\.id) == [other.id])
    }
}

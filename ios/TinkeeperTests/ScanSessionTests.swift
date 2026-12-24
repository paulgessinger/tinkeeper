import Foundation
import Testing
@testable import Tinkeeper

@Suite struct ScanSessionTests {
    private let api = FakeAPI()
    private let session: ScanSession

    init() {
        session = ScanSession(api: api)
    }

    private func scan(_ codes: String..., mode: ScanSession.Mode? = nil) async {
        if let mode { session.mode = mode }
        codes.forEach(session.scanned)
        await session.idle()
    }

    private func adds() -> Int {
        api.sent.count { if case .add = $0 { true } else { false } }
    }

    // MARK: Ask

    @Test func startsWithAsking() async throws {
        let tin = api.addProduct("Tin", code: "1")
        await scan("1")
        let row = try #require(session.rows.first)
        #expect(session.mode == .ask)
        #expect(row.phase == .asking)
        #expect(api.sent.isEmpty)
        #expect(session.unsentRows.count == 1)

        session.choose(.putIn, for: row)
        await session.idle()
        #expect(api.count(of: tin) == 1)
        #expect(row.total == 1)
        #expect(session.unsentRows.isEmpty)
    }

    @Test func askingTwiceForTheSameKeepsBothScans() async throws {
        let tin = api.addProduct("Tin", code: "1")
        await scan("1", "1")
        #expect(session.rows.count == 1)
        session.choose(.putIn, for: session.rows[0])
        await session.idle()
        #expect(api.count(of: tin) == 2)
    }

    @Test func askThenTakeOut() async {
        let tin = api.addProduct("Tin", code: "1", lots: [(api.pantry, nil, 3)])
        await scan("1")
        session.choose(.takeOut, for: session.rows[0])
        await session.idle()
        #expect(api.count(of: tin) == 2)
        #expect(session.rows[0].total == 2)
    }

    @Test func unansweredQuestionDoesNotBlockOthers() async {
        api.addProduct("A", code: "1")
        let b = api.addProduct("B", code: "2")
        await scan("1")
        await scan("2", mode: .putIn)
        #expect(api.count(of: b) == 1)
        #expect(session.rows.map(\.phase) == [.counting, .asking])
    }

    // MARK: Put in

    @Test func putsInAtOnce() async throws {
        let tin = api.addProduct("Tin", code: "1", asksForExpiry: true, itemsPerScan: 6)
        await scan("1", mode: .putIn)
        let row = session.rows[0]
        #expect(api.sent == [.add(
            id: api.sent[0].id, productId: tin.id, locationId: api.pantry.id, expiresOn: nil, count: 6)])
        #expect(row.status == .stored)
        #expect(row.wantsExpiry)
        #expect(session.itemCount == 6)
        #expect(session.feedback?.text == "+6")
    }

    @Test func repeatedScansShareARow() async {
        let tin = api.addProduct("Tin", code: "1")
        api.addProduct("Jar", code: "2")
        await scan("1", "2", "1", mode: .putIn)
        #expect(session.rows.map { $0.target.count } == [2, 1])
        #expect(session.rows[0].product?.id == tin.id)
        #expect(api.count(of: tin) == 2)
        #expect(api.log.count { $0 == .parent } == 1, "The parent's settings are kept for the session")
    }

    @Test func twoQuickScansWhileTheServerIsSlow() async {
        let tin = api.addProduct("Tin", code: "1")
        session.mode = .putIn
        api.isHeld = true
        session.scanned("1")
        session.scanned("1")
        for _ in 0..<10 { await Task.yield() }
        #expect(session.rows.count == 2)
        #expect(api.log.count { $0 == .lookUp } == 1, "One at a time")
        api.release()
        await session.idle()
        #expect(session.rows.count == 1)
        #expect(api.count(of: tin) == 2)
        #expect(Set(api.sent.map(\.id)).count == 2)
    }

    @Test func theModeWhenScannedCounts() async {
        let tin = api.addProduct("Tin", code: "1", lots: [(api.pantry, nil, 5)])
        session.mode = .putIn
        session.scanned("1")
        session.mode = .takeOut
        session.scanned("1")
        await session.idle()
        #expect(api.count(of: tin) == 5)
        #expect(session.rows.map(\.direction) == [.takeOut, .putIn])
    }

    // MARK: Take out

    @Test func takesTheOnlyLot() async {
        let tin = api.addProduct("Tin", code: "1", lots: [(api.pantry, nil, 2)])
        await scan("1", "1", mode: .takeOut)
        #expect(api.count(of: tin) == 0)
        #expect(session.rows.count == 1)
        #expect(session.rows[0].target.count == 2)
        #expect(!session.rows[0].canAddMore)
        #expect(session.feedback?.text == "−1")
    }

    @Test func asksWhichLot() async throws {
        let tin = api.addProduct("Tin", code: "1", lots: [(api.pantry, "2027-01-01", 1), (api.cellar, nil, 2)])
        await scan("1", mode: .takeOut)
        let row = try #require(session.rowChoosingLot)
        #expect(api.sent.isEmpty)
        let lot = try #require(row.product?.lots.last)
        session.choose(lot, for: row)
        await session.idle()
        #expect(session.rowChoosingLot == nil)
        #expect(api.stockLots(of: tin).map(\.count) == [1, 1])
    }

    @Test func closingTheQuestionTakesNothing() async throws {
        api.addProduct("Tin", code: "1", lots: [(api.pantry, nil, 1), (api.cellar, nil, 2)])
        await scan("1", mode: .takeOut)
        session.cancelLotChoice(for: try #require(session.rowChoosingLot))
        #expect(session.rows.isEmpty)

        await scan("1", mode: .ask)
        session.choose(.takeOut, for: session.rows[0])
        await session.idle()
        session.cancelLotChoice(for: try #require(session.rowChoosingLot))
        #expect(session.rows[0].phase == .asking)
        #expect(api.sent.isEmpty)
    }

    @Test func notInStock() async {
        api.addProduct("Tin", code: "1")
        await scan("1", "99", mode: .takeOut)
        #expect(session.rows.map(\.phase) == [.notInStock, .notInStock])
        #expect(api.sent.isEmpty)
        #expect(api.inboxRequests.isEmpty)
        #expect(session.unsentRows.isEmpty)
    }

    @Test func aPackLargerThanTheLotAsksForTheRest() async throws {
        let tin = api.addProduct("Tin", code: "1", itemsPerScan: 3, lots: [(api.pantry, nil, 1), (api.cellar, nil, 5)])
        await scan("1", mode: .takeOut)
        let row = try #require(session.rowChoosingLot)
        session.choose(try #require(row.product?.lots.first { $0.count == 1 }), for: row)
        await session.idle()
        #expect(api.count(of: tin) == 3)
        #expect(session.itemCount == 3)
    }

    // MARK: Unknown

    @Test(arguments: [BarcodeLookup.Status.found, .notFound, .unavailable])
    func unknownGoesToTheInbox(status: BarcodeLookup.Status) async {
        api.unknown("9", status, info: status == .found ? ProductInfo(name: "Oat drink") : nil)
        await scan("9", "9", mode: .putIn)
        #expect(session.rows.count == 1)
        #expect(session.rows[0].target.count == 2)
        #expect(api.inboxItems.map(\.scans) == [1, 1])
        #expect(session.waitingItems.map(\.id) == api.inboxItems.map(\.id))
        #expect(session.unsentRows.isEmpty)
    }

    @Test func sortedItemsStillCount() async {
        await scan("9", "9", mode: .putIn)
        session.markSorted(session.rows[0], as: "Oat drink", count: 2, productId: UUID())
        #expect(session.itemCount == 2)
        #expect(session.waitingItems.isEmpty)
        await scan("8", mode: .putIn)
        session.markSorted(session.rows[0], as: "")
        #expect(session.itemCount == 2)
    }

    @Test(arguments: [
        (BarcodeLookup.Status.notFound, "4337256713443", true), (.found, "4337256713443", false),
        (.unavailable, "4337256713443", false), (.notFound, "2000000000008", false),
    ])
    func offersToAddWhatOpenFoodFactsLacks(status: BarcodeLookup.Status, code: String, isOffered: Bool) async {
        api.unknown(code, status)
        await scan(code, mode: .putIn)
        #expect(session.rows[0].contribution == nil)
        let info = ProductInfo(name: "Potatoes", brand: "REWE")
        session.markSorted(session.rows[0], as: "Potatoes", count: 1, productId: UUID(), info: info)
        #expect(session.rows[0].contribution == (isOffered ? Contribution(code: code, info: info) : nil))
        #expect((session.rows[0].contribution != nil) == isOffered)
    }

    @Test func discardedIsNotOffered() async {
        api.unknown("4337256713443", .notFound)
        await scan("4337256713443", mode: .putIn)
        session.markSorted(session.rows[0], as: "")
        #expect(session.rows[0].contribution == nil)
    }

    @Test func unknownCountCanBeCorrected() async {
        await scan("9", mode: .putIn)
        session.changeCount(of: session.rows[0], by: 1)
        await session.idle()
        #expect(api.inboxItems.count == 2)
        session.changeCount(of: session.rows[0], by: -2)
        await session.idle()
        #expect(api.inboxItems.isEmpty)
        #expect(session.waitingItems.isEmpty)
    }

    @Test func unknownIsSentAgainWithTheSameId() async {
        api.failures[.addToInbox] = [.answerLost]
        await scan("9", mode: .putIn)
        #expect(session.unsentRows.count == 1)
        session.sendAgain(session.rows[0])
        await session.idle()
        #expect(api.inboxRequests.count == 2)
        #expect(Set(api.inboxRequests.map(\.id)).count == 1)
        #expect(api.inboxItems.count == 1)
        #expect(session.waitingItems.count == 1)
    }

    @Test func unknownAfterAsking() async {
        await scan("9")
        #expect(api.inboxRequests.isEmpty)
        session.choose(.putIn, for: session.rows[0])
        await session.idle()
        #expect(api.inboxItems.count == 1)
    }

    @Test func shopInternal() async {
        api.unknown("2", .shopInternal)
        await scan("2", mode: .putIn)
        #expect(session.rows[0].phase == .shopInternal)
        #expect(api.inboxRequests.isEmpty)
        #expect(api.sent.isEmpty)
    }

    // MARK: Labels of shops

    private let label = "2010694000970"

    @Test func labelIsReadForTheForm() async throws {
        api.unknown(label, .shopInternal)
        await scan(label, mode: .putIn)
        let row = session.rows[0], date = try #require(LocalDate("2027-03-12"))
        #expect(session.readingGoal == .label(barcode: label))
        session.labelRead(.init(text: ["Schinken"]))
        #expect(row.labelText == ["Schinken"])
        #expect(session.readingGoal != nil, "Nothing was found yet")
        session.labelRead(.init(weight: 345, text: ["Schinken", "0,345 kg"]))
        #expect(row.readWeight == 345)
        #expect(session.feedback?.text == "345 g")
        #expect(session.readingGoal == .label(barcode: label), "The date is missing")
        session.labelRead(.init(weight: 345, expiresOn: date))
        #expect(row.readDate == date)
        #expect(session.readingGoal == nil)
        #expect(ScanText.read(for: row) == ["345 g", ScanText.date(date)])
        #expect(api.sent.isEmpty, "It only fills in the form")
    }

    @Test func laterDateOnTheLabelReplacesTheFirst() async throws {
        api.unknown(label, .shopInternal)
        await scan(label, mode: .putIn)
        let sold = try #require(LocalDate("2027-03-10")), used = try #require(LocalDate("2027-03-12"))
        session.labelRead(.init(expiresOn: sold))
        session.labelRead(.init(expiresOn: used))
        #expect(session.rows[0].readDate == used)
        #expect(session.readingGoal != nil)
    }

    @Test func offeredDateIsKeptAndTheWeightStillRead() async throws {
        api.unknown(label, .shopInternal)
        await scan(label, mode: .putIn)
        let passed = try #require(LocalDate("2026-03-10")), later = try #require(LocalDate("2027-03-12"))
        session.labelRead(.init(passedOn: passed))
        #expect(session.rows[0].readDate == nil)
        #expect(session.offeredDate == passed)
        session.useOfferedDate()
        #expect(session.offeredDate == nil)
        session.labelRead(.init(weight: 345, expiresOn: later))
        #expect(session.rows[0].readDate == passed, "Chosen by the user")
        #expect(session.rows[0].readWeight == 345)
        #expect(session.readingGoal == nil)
    }

    @Test func labelBelongsToTheLastScan() async {
        api.unknown(label, .shopInternal)
        api.addProduct("Tin", code: "1")
        await scan(label, mode: .putIn)
        await scan("1", mode: .putIn)
        #expect(session.readingGoal == .date)
        session.labelRead(.init(weight: 345))
        #expect(session.rows.allSatisfy { $0.readWeight == nil })
    }

    @Test func takingOutReadsNoLabel() async {
        api.unknown(label, .shopInternal)
        await scan(label, mode: .takeOut)
        #expect(session.readingGoal == nil)
    }

    // MARK: Failing

    @Test(arguments: [true, false])
    func sentAgainWithTheSameId(arrived: Bool) async {
        let tin = api.addProduct("Tin", code: "1")
        api.failures[.send] = [arrived ? .answerLost : .lost]
        await scan("1", mode: .putIn)
        let row = session.rows[0]
        guard case .failed = row.status else { Issue.record("Should have failed"); return }
        #expect(session.unsentRows.count == 1)

        session.sendAgain(row)
        await session.idle()
        #expect(row.status == .stored)
        #expect(api.sent.count == 2)
        #expect(api.sent[0] == api.sent[1])
        #expect(api.count(of: tin) == 1)
    }

    @Test func failedLookupIsTriedAgain() async {
        let tin = api.addProduct("Tin", code: "1")
        api.failures[.lookUp] = [.lost]
        api.failures[.parent] = [.lost]
        await scan("1", mode: .putIn)
        #expect(session.rows[0].hasFailed)
        session.sendAllAgain()
        await session.idle()
        #expect(session.rows[0].hasFailed, "The parent could not be loaded")
        session.sendAllAgain()
        await session.idle()
        #expect(api.count(of: tin) == 1)
        #expect(api.log.count { $0 == .lookUp } == 2)
    }

    @Test func oneFailureDoesNotStopTheOthers() async {
        let a = api.addProduct("A", code: "1"), b = api.addProduct("B", code: "2")
        api.failures[.send] = [.lost]
        await scan("1", "2", mode: .putIn)
        #expect(api.count(of: a) == 0)
        #expect(api.count(of: b) == 1)
        #expect(session.unsentRows.map { $0.product?.id } == [a.id])
    }

    @Test func scanningAgainAfterAFailureSettlesBoth() async {
        let tin = api.addProduct("Tin", code: "1")
        api.failures[.send] = [.answerLost]
        await scan("1", mode: .putIn)
        await scan("1")
        #expect(api.count(of: tin) == 2)
        #expect(session.rows.count == 1)
        #expect(session.unsentRows.isEmpty)
    }

    @Test func takingOutWhatIsGoneMeanwhile() async throws {
        let tin = api.addProduct("Tin", code: "1", lots: [(api.pantry, nil, 1), (api.cellar, nil, 1)])
        await scan("1", mode: .takeOut)
        let row = try #require(session.rowChoosingLot), lot = try #require(row.product?.lots.first)
        api.removeAll(of: tin)
        session.choose(lot, for: row)
        await session.idle()
        #expect(row.status == .failed("not_enough_stock"))
        #expect(row.canBeRemoved)
        session.remove(row)
        #expect(session.rows.isEmpty)
    }

    // MARK: Changing the list

    @Test func plusAndMinus() async {
        let tin = api.addProduct("Tin", code: "1")
        await scan("1", mode: .putIn)
        let row = session.rows[0]
        session.changeCount(of: row, by: 1)
        await session.idle()
        #expect(api.count(of: tin) == 2)
        session.changeCount(of: row, by: -1)
        session.changeCount(of: row, by: -1)
        session.changeCount(of: row, by: -1)
        await session.idle()
        #expect(api.count(of: tin) == 0)
        #expect(session.rows.isEmpty)
    }

    @Test func undoBringsARemovedRowBack() async {
        let tin = api.addProduct("Tin", code: "1")
        await scan("1", mode: .putIn)
        await scan("9")
        for row in session.rows { session.changeCount(of: row, by: -1) }
        await session.idle()
        #expect(session.rows.isEmpty)
        #expect(session.itemCount == 0)
        #expect(api.inboxItems.isEmpty)
        session.undoLast()
        session.undoLast()
        await session.idle()
        #expect(session.rows.count == 2)
        #expect(api.count(of: tin) == 1)
        #expect(api.inboxItems.count == 1)
        session.undoLast()
        session.undoLast()
        await session.idle()
        #expect(session.rows.isEmpty)
        #expect(api.count(of: tin) == 0)
        #expect(api.inboxItems.isEmpty)
        #expect(!session.canUndo)
    }

    @Test func plusBeforeTheAnswerKeepsTheRow() async {
        let tin = api.addProduct("Tin", code: "1")
        await scan("1", mode: .putIn)
        session.changeCount(of: session.rows[0], by: -1)
        session.changeCount(of: session.rows[0], by: 1)
        await session.idle()
        #expect(session.rows.count == 1)
        #expect(api.count(of: tin) == 1)
    }

    @Test func minusOnAPackTakesOneOut() async {
        let tin = api.addProduct("Tin", code: "1", itemsPerScan: 6, lots: [(api.pantry, nil, 2)])
        await scan("1", mode: .putIn)
        session.changeCount(of: session.rows[0], by: -1)
        await session.idle()
        #expect(api.count(of: tin) == 7)
        // Everything can still be undone in reverse.
        session.changeCount(of: session.rows[0], by: -5)
        await session.idle()
        #expect(api.count(of: tin) == 2)
    }

    @Test func minusOnTakenOutPutsBack() async {
        let tin = api.addProduct("Tin", code: "1", itemsPerScan: 2, lots: [(api.pantry, "2027-01-01", 3)])
        await scan("1", mode: .takeOut)
        session.changeCount(of: session.rows[0], by: -1)
        await session.idle()
        #expect(api.stockLots(of: tin).map(\.count) == [2])
        session.changeCount(of: session.rows[0], by: -1)
        await session.idle()
        #expect(api.stockLots(of: tin).map(\.count) == [3])
    }

    @Test func movingIsUndoAndAdd() async throws {
        let tin = api.addProduct("Tin", code: "1", asksForExpiry: true)
        await scan("1", "1", mode: .putIn)
        let row = session.rows[0], date = try #require(LocalDate("2027-03-01"))
        session.setPlace(of: row, to: .init(locationId: api.cellar.id, expiresOn: date))
        await session.idle()
        let lots = api.stockLots(of: tin)
        #expect(lots.map(\.count) == [2])
        #expect(lots.first?.locationId == api.cellar.id)
        #expect(lots.first?.expiresOn == date)
        #expect(!row.wantsExpiry)

        // The next one is a new item, which has its own date.
        await scan("1")
        #expect(session.rows.count == 2)
        #expect(session.rows[0].wantsExpiry)
    }

    @Test func movingFailsHalfway() async {
        let tin = api.addProduct("Tin", code: "1")
        await scan("1", mode: .putIn)
        let row = session.rows[0]
        api.failures[.send] = [nil, .lost]
        session.setPlace(of: row, to: .init(locationId: api.cellar.id))
        await session.idle()
        #expect(api.count(of: tin) == 0)
        #expect(row.hasFailed)
        #expect(row.storedCount == 0)
        #expect(session.unsentRows.count == 1)

        session.sendAgain(row)
        await session.idle()
        #expect(api.stockLots(of: tin).map(\.locationId) == [api.cellar.id])
        #expect(api.sent.suffix(2).first == api.sent.last)
        #expect(!row.hasFailed)
    }

    @Test func movingRefusedAtTheNewPlaceCanGoBack() async {
        let tin = api.addProduct("Tin", code: "1")
        await scan("1", mode: .putIn)
        let row = session.rows[0]
        api.failures[.send] = [nil, .rejected("not_found")]
        session.setPlace(of: row, to: .init(locationId: UUID()))
        await session.idle()
        #expect(row.hasFailed)
        session.setPlace(of: row, to: .init(locationId: api.pantry.id))
        await session.idle()
        #expect(api.count(of: tin) == 1)
        #expect(!row.hasFailed)
    }

    @Test func movingWhatIsGoneLeavesItWhereItWas() async {
        let tin = api.addProduct("Tin", code: "1")
        await scan("1", mode: .putIn)
        let row = session.rows[0]
        api.removeAll(of: tin)
        session.setPlace(of: row, to: .init(locationId: api.cellar.id))
        await session.idle()
        #expect(row.target.place?.locationId == api.pantry.id)
        #expect(row.notice != nil)
        #expect(!row.hasFailed)
        #expect(api.count(of: tin) == 0)
    }

    // MARK: Weights

    private var bagOfCherries: Product {
        api.addProduct("Bag", code: "1", parent: "Cherries", asksForExpiry: true, asksForWeight: true)
    }

    @Test func weightIsOffered() async throws {
        let bag = bagOfCherries
        api.addProduct("Box", code: "2", parent: "Cherries", size: Size(value: 500, unit: .gram))
        api.addProduct("Tin", code: "3", parent: "Other")
        await scan("3", "2", "1", mode: .putIn)
        #expect(session.rows.map(\.wantsWeight) == [true, false, false])
        #expect(api.stockLots(of: bag).map(\.weight) == [nil], "It is put in at once")

        let row = session.rows[0]
        session.setWeight(of: row, to: nil)
        #expect(!row.wantsWeight)
        #expect(row.canBeWeighed, "It can still be added")
        #expect(api.sent.count == 3)
    }

    @Test func noWeightWhenTakingOut() async {
        api.addProduct("Bag", code: "1", asksForWeight: true, lots: [(api.pantry, nil, 1)])
        await scan("1", mode: .takeOut)
        #expect(!session.rows[0].wantsWeight)
    }

    @Test func weightIsUndoAndAdd() async throws {
        let bag = bagOfCherries
        await scan("1", mode: .putIn)
        let row = session.rows[0]
        session.setWeight(of: row, to: 500)
        await session.idle()
        #expect(api.sent.count == 3)
        #expect(api.sent[1] == .undo(id: api.sent[1].id, eventId: api.sent[0].id))
        #expect(api.sent[2] == .add(
            id: api.sent[2].id, productId: bag.id, locationId: api.pantry.id, expiresOn: nil, weight: 500, count: 1))
        #expect(api.stockLots(of: bag).map(\.weight) == [500])
        #expect(!row.wantsWeight)
        #expect(row.wantsExpiry, "The date is another question")
        #expect(ScanText.weight(of: row) == "500 g")

        session.undoLast()
        await session.idle()
        #expect(api.stockLots(of: bag).map(\.weight) == [nil])
        #expect(ScanText.weight(of: row) == nil)
    }

    @Test func differentWeightsAreTwoRows() async {
        let bag = bagOfCherries
        for weight in [500, 480] {
            await scan("1", mode: .putIn)
            session.setWeight(of: session.rows[0], to: weight)
            await session.idle()
        }
        #expect(session.rows.map(\.weight) == [480, 500])
        #expect(api.stockLots(of: bag).map(\.weight) == [500, 480])
        #expect(api.count(of: bag) == 2)
        #expect(ScanText.outcome(of: session.rows[0]) != ScanText.outcome(of: session.rows[1]))
    }

    /// Whatever was answered for the first one. Typing its weight must not give it to the second.
    @Test(arguments: [false, true])
    func eachOneIsAskedForItsWeight(refused: Bool) async {
        let bag = bagOfCherries
        await scan("1", mode: .putIn)
        let first = session.rows[0]
        if refused { session.setWeight(of: first, to: nil) }
        await scan("1", mode: .putIn)
        #expect(session.rows.count == 2)
        #expect(session.rows[0].wantsWeight)
        session.setWeight(of: first, to: 500)
        await session.idle()
        #expect(first.target.count == 1)
        #expect(api.stockLots(of: bag).map(\.weight) == [nil, 500])
        #expect(api.stockLots(of: bag).map(\.count) == [1, 1])
    }

    @Test func dateAndWeightKeepEachOther() async {
        let bag = bagOfCherries
        await scan("1", mode: .putIn)
        let row = session.rows[0]
        session.setWeight(of: row, to: 500)
        session.setExpiry(of: row, to: date)
        await session.idle()
        #expect(row.target.place == .init(locationId: api.pantry.id, expiresOn: date, weight: 500))
        session.setWeight(of: row, to: 480)
        await session.idle()
        #expect(api.stockLots(of: bag).map(\.expiresOn) == [date])
        #expect(api.stockLots(of: bag).map(\.weight) == [480])
        session.changeCount(of: row, by: 1)
        await session.idle()
        #expect(api.stockLots(of: bag).map(\.count) == [2])
        #expect(ScanText.weight(of: row) == "480 g each")
    }

    @Test func settingChangedMeanwhile() async throws {
        let bag = api.addProduct("Bag", code: "1", parent: "Cherries")
        await scan("1", mode: .putIn)
        let row = session.rows[0]
        #expect(!row.canBeWeighed)
        api.ask(forWeightOf: bag.parent.id)
        await session.refresh(bag.parent.id)
        #expect(row.canBeWeighed)
        #expect(!row.wantsWeight, "It is only offered, as it was not asked for when scanned")
    }

    // MARK: Dates read by the camera

    private var date: LocalDate { LocalDate("2027-03-12")! }
    private var otherDate: LocalDate { LocalDate("2028-01-31")! }

    @Test func dateBelongsToTheLastScan() async {
        let tin = api.addProduct("Tin", code: "1"), jar = api.addProduct("Jar", code: "2")
        await scan("1", mode: .putIn)
        await scan("2")
        #expect(session.awaitsDate)
        session.dateRead(date)
        await session.idle()
        #expect(api.stockLots(of: tin).map(\.expiresOn) == [nil])
        #expect(api.stockLots(of: jar).map(\.expiresOn) == [date])

        // Only the first one counts, until the next barcode.
        #expect(!session.awaitsDate)
        session.dateRead(otherDate)
        await scan("1")
        session.dateRead(otherDate)
        await session.idle()
        #expect(api.stockLots(of: jar).map(\.expiresOn) == [date])
        #expect(api.stockLots(of: tin).map(\.expiresOn) == [otherDate])
    }

    @Test func sameProductWithAnotherDate() async {
        let tin = api.addProduct("Tin", code: "1")
        for day in [date, otherDate] {
            await scan("1", mode: .putIn)
            session.dateRead(day)
            await session.idle()
        }
        #expect(session.rows.count == 2)
        #expect(Set(api.stockLots(of: tin).map(\.expiresOn)) == [date, otherDate])
        #expect(api.count(of: tin) == 2)
    }

    @Test func passedDateIsOnlyOffered() async {
        let tin = api.addProduct("Tin", code: "1")
        await scan("1", mode: .putIn)
        session.dateRead(date, hasPassed: true)
        await session.idle()
        #expect(session.offeredDate == date)
        #expect(api.stockLots(of: tin).map(\.expiresOn) == [nil])
        session.useOfferedDate()
        await session.idle()
        #expect(session.offeredDate == nil)
        #expect(api.stockLots(of: tin).map(\.expiresOn) == [date])
    }

    @Test func passedDateMakesWayForAnother() async {
        let tin = api.addProduct("Tin", code: "1")
        await scan("1", mode: .putIn)
        session.dateRead(date, hasPassed: true)
        session.dateRead(otherDate)
        await session.idle()
        #expect(session.offeredDate == nil)
        #expect(api.stockLots(of: tin).map(\.expiresOn) == [otherDate])
        session.scanned("1")
        session.dateRead(date, hasPassed: true)
        session.scanned("1")
        #expect(session.offeredDate == nil)
        await session.idle()
    }

    @Test func dateBeforeTheAnswerArrives() async {
        let tin = api.addProduct("Tin", code: "1", asksForExpiry: true)
        session.mode = .putIn
        session.scanned("1")
        session.dateRead(date)
        await session.idle()
        #expect(api.stockLots(of: tin).map(\.expiresOn) == [date])
        #expect(!session.rows[0].wantsExpiry)
        #expect(adds() == 1, "Stored with its date at once")
    }

    @Test func dateWhileAsking() async {
        let tin = api.addProduct("Tin", code: "1")
        await scan("1")
        session.dateRead(date)
        #expect(session.rows[0].phase == .asking)
        session.choose(.putIn, for: session.rows[0])
        await session.idle()
        #expect(api.stockLots(of: tin).map(\.expiresOn) == [date])
    }

    @Test func noDateWhenTakingOut() async {
        let tin = api.addProduct("Tin", code: "1", lots: [(api.pantry, nil, 3)])
        await scan("1", mode: .takeOut)
        #expect(!session.awaitsDate)
        session.dateRead(date)
        await session.idle()
        #expect(api.stockLots(of: tin).map(\.expiresOn) == [nil])
    }

    @Test func undoOfADate() async {
        let tin = api.addProduct("Tin", code: "1")
        await scan("1", mode: .putIn)
        session.dateRead(date)
        await session.idle()
        session.undoLast()
        await session.idle()
        #expect(api.stockLots(of: tin).map(\.expiresOn) == [nil])
        #expect(api.count(of: tin) == 1)
        #expect(!session.awaitsDate, "It may still be in view")
    }

    @Test func refusedDateIsNotReadAgain() async {
        _ = api.addProduct("Tin", code: "1", asksForExpiry: true)
        await scan("1", mode: .putIn)
        session.setExpiry(of: session.rows[0], to: nil)
        #expect(!session.awaitsDate)
        #expect(!session.rows[0].wantsExpiry)
    }

    @Test func dateOfAnUnknownProduct() async {
        await scan("9", "9", mode: .putIn)
        session.dateRead(date)
        await session.idle()
        #expect(api.inboxItems.map(\.expiresOn) == [date, date])
        #expect(session.unsentRows.isEmpty)
        #expect(session.waitingItems.count == 2)
        session.undoLast()
        await session.idle()
        #expect(api.inboxItems.map(\.expiresOn) == [nil, nil])
        await scan("9")
        #expect(session.rows.count == 1)
    }

    @Test func dateOfAnUnknownProductSortedMeanwhile() async {
        await scan("9", mode: .putIn)
        api.failures[.discard] = [.rejected("already_resolved")]
        session.dateRead(date)
        await session.idle()
        #expect(session.rows[0].target.count == 0)
        #expect(session.rows[0].notice != nil)
        #expect(session.unsentRows.isEmpty)
        #expect(api.inboxRequests.count == 1)
    }

    @Test func rowsOfOneBarcodeAreSortedTogether() async {
        for day in [date, otherDate] {
            await scan("9", mode: .putIn)
            session.dateRead(day)
            await session.idle()
        }
        #expect(session.rows.count == 2)
        session.markSorted(session.rows[0], as: "Oat drink", count: 2, productId: UUID())
        #expect(session.waitingItems.isEmpty)
        #expect(session.itemCount == 2)
    }

    // MARK: After the page of a parent product was open

    @Test func refreshingBringsRowsUpToDate() async throws {
        let tin = api.addProduct("Tin", code: "1", lots: [(api.pantry, nil, 5)])
        api.addProduct("Jar", code: "2", parent: "Jars")
        await scan("1", mode: .takeOut)
        let row = try #require(session.rows.first)
        #expect(row.parent?.name == "Parent")
        #expect(row.total == 4)
        api.removeAll(of: tin)
        api.move(tin, to: api.addParent("Tins"))
        await session.refresh(tin.parent.id)
        #expect(row.parent?.name == "Tins")
        #expect(row.total == 0)
        #expect(!row.canAddMore)
        await scan("2", mode: .putIn)
        let calls = api.log.count
        await session.refresh(tin.parent.id)
        #expect(api.log.count == calls)
    }

    /// Nothing leads to the page of what was deleted there.
    @Test func refreshingAfterDeleting() async throws {
        let tin = api.addProduct("Tin", code: "1", lots: [(api.pantry, nil, 1)])
        api.addProduct("Jar", code: "2")
        api.addProduct("Other", code: "3", parent: "Other", lots: [(api.pantry, nil, 1)])
        await scan("1", mode: .takeOut)
        await scan("2")
        await scan("2", mode: .ask)
        await scan("3", mode: .takeOut)
        #expect(session.rows.map(\.phase) == [.counting, .asking, .notInStock, .counting])
        session.parentOfNext = try await api.parent(tin.parent.id).parent
        try await api.deleteParent(tin.parent.id, productCount: 2)
        await session.refresh(tin.parent.id)

        #expect(session.rows.map(\.phase) == [.counting, .asking, .deleted, .deleted])
        #expect(session.rows.map(\.parent?.name) == ["Other", nil, nil, nil])
        #expect(session.rows[1].isUnknown, "Its barcode is free again")
        #expect(session.parentOfNext == nil)
        #expect(session.rows[2].canBeRemoved && session.rows[3].canBeRemoved)
        #expect(session.unsentRows.count == 1)
        session.undoLast()
        await session.idle()
        #expect(session.rows.map(\.phase) == [.asking, .deleted, .deleted], "Only what still exists can be undone")
        #expect(!session.canUndo)

        session.choose(.putIn, for: session.rows[0])
        await session.idle()
        #expect(api.inboxItems.map(\.code) == ["2"])
    }

    @Test func refreshingAfterDeletingOnlyAProduct() async throws {
        let tin = api.addProduct("Tin", code: "1", lots: [(api.pantry, nil, 1)])
        api.addProduct("Jar", code: "2")
        await scan("1", mode: .takeOut)
        await scan("2", mode: .putIn)
        try await api.deleteProduct(tin.id)
        await session.refresh(tin.parent.id)
        #expect(session.rows.map(\.phase) == [.counting, .deleted])
        #expect(session.rows[0].parent?.id == tin.parent.id)
        #expect(session.rows[0].total == 1)
    }

    /// The page was opened for one parent product, and led to another one by merging.
    @Test func refreshingAfterDeletingOnThePageOfAnother() async throws {
        let tin = api.addProduct("Tin", code: "1", parent: "Tins", lots: [(api.pantry, nil, 1)])
        await scan("1", mode: .takeOut)
        try await api.deleteProduct(tin.id)
        await session.refresh(deletedParents: [], deletedProducts: [tin.id], besides: UUID())
        #expect(session.rows.map(\.phase) == [.deleted])
    }

    /// Without a barcode to look up.
    @Test func whatWasAddedByHandLeadsNowhereAfterDeleting() async throws {
        let parent = api.addParent("Cherries")
        let product = try await api.createProduct(ProductCreate(id: UUID(), parentId: parent.id))
        session.markAdded(AddedItems(product: product, count: 1), for: nil)
        #expect(session.rows[0].parent?.id == parent.id)
        try await api.deleteParent(parent.id, productCount: 1)
        await session.refresh(parent.id)
        #expect(session.rows[0].parent == nil)
    }

    @Test func sortedRowsKnowTheirParent() async {
        await scan("9", mode: .putIn)
        #expect(session.rows[0].parent == nil)
        let parent = ParentRef(id: UUID(), name: "Oat drink")
        session.markSorted(session.rows[0], as: "Oat drink", count: 1, productId: UUID(), parent: parent)
        #expect(session.rows[0].parent == parent)
    }

    // MARK: Discarding a row

    @Test func discardingTakesEverythingBack() async throws {
        let tin = api.addProduct("Tin", code: "1")
        await scan("1", "1", "9", mode: .putIn)
        for row in session.rows { session.discard(row) }
        await session.idle()
        #expect(session.rows.isEmpty)
        #expect(api.count(of: tin) == 0)
        #expect(api.inboxItems.isEmpty)
        session.undoLast()
        session.undoLast()
        await session.idle()
        #expect(session.rows.count == 2)
        #expect(api.count(of: tin) == 2)
        #expect(api.inboxItems.count == 1)
    }

    @Test func discardingPutsBackWhatWasTaken() async {
        let jar = api.addProduct("Jar", code: "1", lots: [(api.pantry, nil, 4)])
        await scan("1", mode: .takeOut)
        #expect(api.count(of: jar) == 3)
        session.discard(session.rows[0])
        await session.idle()
        #expect(session.rows.isEmpty)
        #expect(api.count(of: jar) == 4)
    }

    @Test func discardingRefusedKeepsTheRow() async {
        let tin = api.addProduct("Tin", code: "1")
        await scan("1", mode: .putIn)
        api.removeAll(of: tin)
        session.discard(session.rows[0])
        await session.idle()
        #expect(session.rows.count == 1)
        #expect(session.rows[0].notice != nil)
    }

    @Test func discardingAQuestion() async {
        _ = api.addProduct("Tin", code: "1")
        await scan("1", mode: .ask)
        session.discard(session.rows[0])
        #expect(session.rows.isEmpty)
        #expect(api.sent.isEmpty)
    }

    // MARK: Undo

    @Test func undoesInReverseOrder() async {
        let tin = api.addProduct("Tin", code: "1")
        let jar = api.addProduct("Jar", code: "2", lots: [(api.pantry, nil, 4)])
        await scan("1", mode: .putIn)
        await scan("2", mode: .takeOut)
        session.setPlace(of: session.rows[1], to: .init(locationId: api.cellar.id))
        await session.idle()

        session.undoLast()
        await session.idle()
        #expect(api.stockLots(of: tin).map(\.locationId) == [api.pantry.id])
        session.undoLast()
        await session.idle()
        #expect(api.count(of: jar) == 4)
        #expect(session.rows.count == 1)
        session.undoLast()
        await session.idle()
        #expect(api.count(of: tin) == 0)
        #expect(session.rows.isEmpty)
        #expect(!session.canUndo)
    }

    @Test func undoOfSomethingNotKnownToHaveArrived() async {
        let tin = api.addProduct("Tin", code: "1")
        api.failures[.send] = [.answerLost]
        await scan("1", mode: .putIn)
        session.undoLast()
        await session.idle()
        #expect(api.count(of: tin) == 0)
        #expect(session.rows.isEmpty)
    }

    @Test func undoWhileStillSending() async {
        let tin = api.addProduct("Tin", code: "1")
        await scan("1", mode: .putIn)
        api.isHeld = true
        session.changeCount(of: session.rows[0], by: 1)
        for _ in 0..<5 { await Task.yield() }
        session.undoLast()
        api.release()
        await session.idle()
        #expect(api.count(of: tin) == 1)
    }

    @Test func undoOfAnUnknownProduct() async {
        await scan("9", mode: .putIn)
        session.undoLast()
        await session.idle()
        #expect(api.inboxItems.isEmpty)
        #expect(session.rows.isEmpty)
    }

    @Test func undoRefusedKeepsTheRow() async {
        let tin = api.addProduct("Tin", code: "1")
        await scan("1", mode: .putIn)
        api.removeAll(of: tin)
        session.undoLast()
        await session.idle()
        #expect(session.rows.count == 1)
        #expect(session.rows[0].target.count == 1)
        #expect(session.rows[0].notice != nil)
    }

    @Test func undoneElsewhere() async {
        let tin = api.addProduct("Tin", code: "1")
        await scan("1", mode: .putIn)
        _ = try? await api.send(.undo(id: UUID(), eventId: api.sent[0].id))
        session.undoLast()
        await session.idle()
        #expect(session.rows.isEmpty)
        #expect(api.count(of: tin) == 0)
    }
}

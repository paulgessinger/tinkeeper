import Foundation
import Testing
@testable import Tinkeeper

/// Taking a part out of an item, such as two eggs out of a box. The rules have their own tests for it.
struct PartTests {
    private let box = Part(value: 6, unit: .pieces)

    // MARK: Typing

    @Test func typedAmounts() {
        var eggs = PartDraft(of: box, value: 1)
        #expect(eggs.part == Part(value: 1, unit: .pieces))
        for (text, value) in [("2", 2), ("6", 6), (" 3 ", 3)] {
            eggs.text = text
            #expect(eggs.part?.value == value && !eggs.isInvalid)
        }
        #expect(eggs.isAll == false)
        for text in ["0", "7", "1.5", "x"] {
            eggs.text = text
            #expect(eggs.part == nil && eggs.isInvalid && eggs.problem != nil, "\(text)")
        }
        eggs.text = ""
        #expect(eggs.part == nil && !eggs.isInvalid && eggs.problem == nil)
        eggs.count += 1
        #expect(eggs.count == 1)
        eggs.count = 9
        #expect(eggs.count == 6 && eggs.isAll)
    }

    @Test func typedWeights() {
        var flour = PartDraft(of: Part(value: 1000, unit: .gram))
        #expect(flour.units.count == 2 && flour.unit.factor == 1)
        flour.text = "250"
        #expect(flour.part == Part(value: 250, unit: .gram))
        flour.unit = flour.units.first { $0.factor == 1000 }!
        #expect(flour.part == nil && flour.isInvalid, "250 kg are not in it")
        func problem() -> String? { flour.problem.map { String(localized: $0) } }
        #expect(problem() == "There is not more than 1 kg in it.")
        flour.text = "20000"
        #expect(problem() == "There is not more than 1 kg in it.")
        flour.text = "0"
        #expect(problem() == "Enter an amount of at least 1 g.")
        flour.text = "0.25"
        #expect(flour.part == Part(value: 250, unit: .gram))
    }

    // MARK: Texts

    private func product(_ size: Size?, _ lots: [Lot] = []) -> Product {
        Product(
            id: UUID(), parent: ParentRef(id: UUID(), name: "Eggs"), info: ProductInfo(name: "Eggs", size: size),
            displayName: "Eggs", editedFields: [], barcodes: [], count: lots.count, lots: lots)
    }

    private func lot(weight: Int? = nil, left: Part? = nil, expiresOn: String? = nil) -> Lot {
        Lot(
            id: UUID(), productId: UUID(), locationId: UUID(), expiresOn: expiresOn.flatMap { LocalDate($0) },
            weight: weight, left: left, count: 1)
    }

    @Test func whatIsLeft() {
        let eggs = product(Size(box))
        #expect(StockText.left(of: lot(), in: eggs) == nil)
        #expect(lot().held(in: eggs) == box)
        #expect(StockText.left(of: lot(left: Part(value: 4, unit: .pieces)), in: eggs) == "4 of 6 pieces left")
        let bag = lot(weight: 480, left: Part(value: 280, unit: .gram))
        #expect(StockText.left(of: bag, in: product(nil)) == "280 g of 480 g left")
        #expect(StockText.left(of: lot(left: Part(value: 4, unit: .pieces)), in: product(nil)) == "4 pieces left")
        // Nobody knows what is in it, or there is only one.
        #expect(!lot().isDivisible(in: product(nil)))
        #expect(!lot(left: Part(value: 1, unit: .pieces)).isDivisible(in: eggs))
    }

    @Test func sentences() {
        func sentence(_ type: StockEvent.Kind, _ delta: Int, amount: Int? = nil, left: Int? = nil) -> String {
            var event = StockEvent(
                id: UUID(), type: type, productId: UUID(), productName: "Eggs", parent: ParentRef(id: UUID(), name: "Eggs"),
                delta: delta, userName: "A", createdAt: .now, undoes: nil, undoneBy: nil)
            event.amount = amount.map { Part(value: $0, unit: .pieces) }
            event.left = left.map { Part(value: $0, unit: .pieces) }
            return StockText.sentence(for: event)
        }
        #expect(sentence(.use, 0, amount: 2, left: 4) == "Used 2 pieces of Eggs, 4 pieces left")
        #expect(sentence(.use, -1, amount: 4) == "Used the last 4 pieces of Eggs")
        #expect(sentence(.discard, 0, amount: 1, left: 5) == "Discarded 1 piece of Eggs, 5 pieces left")
        #expect(sentence(.undo, 0, amount: 2) == "Put 2 pieces of Eggs back, full again")
        #expect(sentence(.use, -1, left: 4) == "Used 1 Eggs, with 4 pieces in it")
        #expect(sentence(.add, 1, left: 4) == "Put in 1 Eggs, with 4 pieces in it")
    }

    // MARK: What is asked

    private func detail(asks: Bool, _ lots: [Lot]) throws -> ParentDetail {
        var detail = try ExampleAPI.load("parent", as: ParentDetail.self)
        detail.parent.asksForAmount = asks
        var product = product(Size(box))
        product.lots = lots.map { lot in
            Lot(
                id: lot.id, productId: product.id, locationId: lot.locationId, expiresOn: lot.expiresOn,
                left: lot.left, count: lot.count)
        }
        detail.products = [product]
        return detail
    }

    @Test func questions() throws {
        func start(asks: Bool, _ lots: [Lot]) throws -> String {
            switch TakeQuestion.start(.takeOut, in: try detail(asks: asks, lots)) {
            case .take: "take"
            case let .ask(question): question.lot == nil ? "which" : "how much"
            case .nothingLeft: "nothing"
            }
        }
        let last = lot(left: Part(value: 1, unit: .pieces))
        #expect(try start(asks: true, [lot()]) == "how much")
        #expect(try start(asks: true, [last]) == "take", "The last egg is all of it")
        #expect(try start(asks: false, [lot()]) == "take")
        #expect(try start(asks: true, [lot(), last]) == "which")
        #expect(try start(asks: true, []) == "nothing")
    }

    @Test func openedComesFirst() throws {
        let full = lot(), opened = lot(left: Part(value: 4, unit: .pieces)), dated = lot(expiresOn: "2027-05-01")
        let products = try detail(asks: true, [full, opened, dated]).products
        #expect(LotChoice.all(in: products).map(\.lot.id) == [dated.id, opened.id, full.id])
    }

    // MARK: On this phone

    @Test func withoutAServer() async throws {
        let url = URL.temporaryDirectory.appending(path: "PartTests-\(UUID())/household.sqlite")
        let source = OpenFoodFacts(
            transport: FakeOpenFoodFacts(), pictures: url.deletingLastPathComponent().appending(path: "pictures"))
        let api = LocalAPI(url, firstLocations: ["Pantry"], source: source)
        let location = try #require(await api.stock().locations.first)
        let parent = try await api.createParent(ParentCreate(
            id: UUID(), name: "Eggs", defaultLocationId: location.id, minimum: Minimum(value: 12, unit: .pieces),
            asksForAmount: true))
        #expect(parent.asksForAmount)
        let product = try await api.createProduct(
            ProductCreate(id: UUID(), parentId: parent.id, edits: ProductInfo(size: Size(box))))
        let added = try await api.send(.add(
            id: UUID(), productId: product.id, locationId: location.id, expiresOn: nil, count: 2))
        #expect(!added.parent.isLow)
        let lot = try #require(added.lots.first)
        let taken = try await api.send(
            .use(id: UUID(), lotId: lot.id, count: 1, amount: Part(value: 2, unit: .pieces)))
        #expect((taken.parent.count, taken.parent.started, taken.parent.isLow) == (2, 1, true))
        #expect(taken.parent.total == Size(value: 10, unit: .pieces))
        #expect(StockText.sentence(for: taken.event) == "Used 2 pieces of Eggs, 4 pieces left")
        #expect(StockText.opened(of: taken.parent) == "1 opened")

        let opened = try #require(await api.parent(parent.id).products[0].lots.first { $0.left != nil })
        let found = try await api.send(
            .setLeft(id: UUID(), lotId: opened.id, left: Part(value: 3, unit: .pieces), count: 1))
        #expect(StockText.sentence(for: found.event) == "Changed what’s left in 1 Eggs to 3 pieces")
        let back = try await api.send(.undo(id: UUID(), eventId: found.event.id))
        #expect(StockText.sentence(for: back.event) == "Changed what’s left in 1 Eggs back to 4 pieces")
        let full = try await api.send(.undo(id: UUID(), eventId: taken.event.id))
        #expect(StockText.sentence(for: full.event) == "Put 2 pieces of Eggs back, full again")
        #expect(full.parent.started == 0)
        let half = try await api.send(.add(
            id: UUID(), productId: product.id, locationId: location.id, expiresOn: nil,
            left: Part(value: 4, unit: .pieces), count: 1))
        #expect(half.parent.total == Size(value: 16, unit: .pieces))
    }
}

/// The same with the scanner.
@MainActor struct ScanPartTests {
    private let api = FakeAPI()
    private let box = Size(value: 6, unit: .pieces)

    private func scan(_ code: String, times: Int = 1, mode: ScanSession.Mode = .takeOut) async -> ScanSession {
        let session = ScanSession(api: api)
        session.mode = mode
        for _ in 0..<times { session.scanned(code) }
        await session.idle()
        return session
    }

    @Test func asksHowMuch() async throws {
        api.addProduct("Eggs", code: "1", asksForAmount: true, size: box, lots: [(api.pantry, nil, 1)])
        let session = await scan("1")
        let row = try #require(session.rowChoosingLot)
        let lot = try #require(session.question(for: row)?.lot)
        #expect(api.sent.isEmpty)
        session.choose(lot, amount: Part(value: 2, unit: .pieces), for: row)
        await session.idle()
        #expect(row.phase == .counting && row.isUpToDate && !row.canAddMore)
        #expect(ScanText.part(of: row) == ["Taken out 2 pieces", "4 pieces left"])
        #expect(api.lots.filter { $0.count > 0 }.map(\.left) == [Part(value: 4, unit: .pieces)])

        session.changeCount(of: row, by: -1)
        await session.idle()
        #expect(row.isUpToDate && api.lots.filter { $0.count > 0 }.map(\.left) == [nil])
    }

    @Test func wholePackage() async throws {
        let eggs = api.addProduct("Eggs", code: "1", asksForAmount: true, size: box, lots: [(api.pantry, nil, 1)])
        let session = await scan("1")
        let row = try #require(session.rowChoosingLot)
        session.choose(try #require(session.question(for: row)?.lot), for: row)
        await session.idle()
        #expect(api.count(of: eggs) == 0 && row.part == nil)
    }

    /// Each scan is another question, as each can be about another amount.
    @Test func severalScans() async throws {
        api.addProduct("Eggs", code: "1", asksForAmount: true, size: box, lots: [(api.pantry, nil, 1)])
        let session = await scan("1", times: 2)
        #expect(session.rows.count == 2)
        for value in [2, 3] {
            let row = try #require(session.rowChoosingLot), lot = try #require(session.question(for: row)?.lot)
            session.choose(lot, amount: Part(value: value, unit: .pieces), for: row)
            await session.idle()
        }
        #expect(session.rows.map(\.part?.value) == [3, 2])
        #expect(api.lots.filter { $0.count > 0 }.map(\.left?.value) == [1])
    }

    /// The next question waits for the answer to the change before, as the box is another lot after it.
    @Test func questionsWaitForEachOther() async throws {
        let eggs = api.addProduct("Eggs", code: "1", asksForAmount: true, size: box, lots: [(api.pantry, nil, 1)])
        let session = await scan("1", times: 3)
        let first = try #require(session.rowChoosingLot)
        session.choose(try #require(session.question(for: first)?.lot), amount: Part(value: 5, unit: .pieces), for: first)
        #expect(session.rowChoosingLot == nil)
        await session.idle()
        // The last egg is all of it, so there is nothing to ask. Then there is none.
        #expect(session.rowChoosingLot == nil && api.count(of: eggs) == 0)
        #expect(session.rows.map(\.phase) == [.notInStock, .counting, .counting])
        #expect(session.rows.allSatisfy { $0.failure == nil })
    }

    @Test func closingTheQuestionBringsScansTogether() async throws {
        api.addProduct("Eggs", code: "1", asksForAmount: true, size: box, lots: [(api.pantry, nil, 1)])
        let session = await scan("1", times: 2, mode: .ask)
        session.choose(.takeOut, for: session.rows[0])
        await session.idle()
        #expect(session.rows.count == 2)
        session.cancelLotChoice(for: try #require(session.rowChoosingLot))
        #expect(session.rows.map(\.phase) == [.asking] && session.rows[0].scans == 2)
    }

    /// Counting down puts back an item with what was in it.
    @Test func putsBackWhatWasOpened() async throws {
        let row = ScanRow(code: "1", mode: .takeOut)
        row.product = api.addProduct("Eggs", code: "1", size: box)
        row.phase = .counting
        let lot = Lot(
            id: UUID(), productId: UUID(), locationId: api.pantry.id, left: Part(value: 4, unit: .pieces), count: 0)
        row.lot = lot
        row.stored = [.init(id: UUID(), delta: 2, lotId: lot.id)]
        row.target.count = 1
        guard case let .event(.add(_, _, _, _, _, left, 1, _), _) = row.nextStep() else {
            Issue.record("Nothing is put back")
            return
        }
        #expect(left == lot.left)
    }

    @Test func doesNotAskWithoutTheSetting() async {
        let eggs = api.addProduct("Eggs", code: "1", size: box, lots: [(api.pantry, nil, 1)])
        let session = await scan("1")
        #expect(session.rowChoosingLot == nil && api.count(of: eggs) == 0)
    }

    /// Six cans with one barcode are six whole items.
    @Test func multipacksAreWhole() async {
        let cans = api.addProduct(
            "Cans", code: "1", asksForAmount: true, size: Size(value: 330, unit: .millilitre), itemsPerScan: 6,
            lots: [(api.pantry, nil, 6)])
        let session = await scan("1")
        #expect(session.rowChoosingLot == nil && api.count(of: cans) == 0)
    }
}

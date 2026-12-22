import Foundation
import Testing
@testable import Tinkeeper

private func parent(
    _ name: String, count: Int = 1, minimum: Int? = nil, locations: [UUID] = [], home: UUID = UUID(),
    expiry: String? = nil, packages: [Package] = []
) -> ParentSummary {
    let missing = max(0, (minimum ?? 0) - count)
    return ParentSummary(
        id: UUID(), name: name, count: count, minimum: minimum.map { Minimum(value: Double($0), unit: .items) },
        held: minimum.map { _ in Double(count) }, isLow: missing > 0,
        defaultLocationId: home, asksForExpiry: false, locationIds: locations,
        nextExpiry: expiry.flatMap { LocalDate($0) }, packages: packages,
        missing: missing > 0
            ? Package(productId: packages.last?.productId ?? UUID(), shape: packages.last?.shape ?? .other, count: missing)
            : nil)
}

private func event(
    _ type: StockEvent.Kind, delta: Int, at date: Date = .now, undoneBy: UUID? = nil
) -> StockEvent {
    StockEvent(
        id: UUID(), type: type, productId: UUID(), productName: "Jam",
        parent: ParentRef(id: UUID(), name: "Jam"), delta: delta, userName: "Demo", createdAt: date,
        undoes: nil, undoneBy: undoneBy)
}

@Suite struct StockListTests {
    let pantry = Location(id: UUID(), name: "Pantry")
    let cellar = Location(id: UUID(), name: "Cellar")
    let fridge = Location(id: UUID(), name: "Fridge")

    private var stock: Stock {
        Stock(
            parents: [
                parent("Rice", locations: [pantry.id], expiry: "2027-03-01"),
                parent("Apple juice", locations: [cellar.id]),
                parent("Oil", count: 0, minimum: 2, home: pantry.id),
                parent("Forgotten", count: 0),
                parent("Eggs", locations: [pantry.id, cellar.id], expiry: "2027-01-01"),
            ],
            useSoon: [], locations: [cellar, fridge, pantry], inboxCount: 0)
    }

    private func names(_ filter: StockList.Filter, _ order: StockList.Order = .name) -> [String] {
        StockList.parents(in: stock, filter: filter, order: order).map(\.name)
    }

    @Test func filters() {
        #expect(names(.all) == ["Oil", "Apple juice", "Eggs", "Rice"])
        #expect(names(.low) == ["Oil"])
        #expect(names(.location(cellar.id)) == ["Apple juice", "Eggs"])
        #expect(names(.location(pantry.id)) == ["Oil", "Eggs", "Rice"])
    }

    @Test func expiryOrderPutsMissingDatesLast() {
        #expect(names(.all, .expiry) == ["Eggs", "Rice", "Apple juice", "Oil"])
    }

    @Test func onlyLocationsInUse() {
        #expect(StockList.locations(in: stock) == [cellar, pantry])
    }

    @Test func filterEndsWithItsReason() {
        #expect(StockList.valid(.location(fridge.id), in: stock) == .all)
        #expect(StockList.valid(.location(cellar.id), in: stock) == .location(cellar.id))
        var full = stock
        full.parents.removeAll(where: \.isLow)
        #expect(StockList.valid(.low, in: full) == .all)
    }
}

@Suite struct ShelfLineTests {
    private func tins(_ count: Int, minimum: Int? = nil) -> ParentSummary {
        parent(
            "Tins", count: count, minimum: minimum,
            packages: [Package(productId: UUID(), shape: .tin, count: count)])
    }

    private func width(_ line: ShelfLine) -> CGFloat {
        let label = line.hidden > 0 ? ShelfLine.labelWidth : 0
        return line.items.reduce(label - ShelfLine.gap) { $0 + $1.width + ShelfLine.gap }
    }

    @Test func everythingFits() {
        let line = ShelfLine(parent: tins(7), width: 144)
        #expect(line.items.count == 7)
        #expect(line.hidden == 0)
    }

    @Test func missingItemsAreOutlined() {
        let line = ShelfLine(parent: tins(1, minimum: 3), width: 144)
        #expect(line.items.map(\.isMissing) == [false, true, true])
    }

    @Test(arguments: [8, 40, 10_000])
    func manyItemsStayInside(count: Int) {
        let line = ShelfLine(parent: tins(count), width: 144)
        #expect(width(line) <= 144)
        #expect(!line.items.isEmpty)
        #expect(line.items.count + line.hidden == count)
    }

    @Test func oneOutlineStaysWhenFull() {
        let line = ShelfLine(parent: tins(40, minimum: 60), width: 144)
        #expect(width(line) <= 144)
        #expect(line.items.last?.isMissing == true)
        #expect(line.items.count { !$0.isMissing } + line.hidden == 40)
    }

    @Test func manyMissing() {
        let line = ShelfLine(parent: tins(1, minimum: 500), width: 144)
        #expect(width(line) <= 144)
        #expect(line.hidden == 0)
        #expect(line.items.first?.isMissing == false)
    }

    @Test func nothingLeftHasAnOutline() {
        let line = ShelfLine(parent: parent("Gone", count: 0, minimum: 2), width: 144)
        #expect(line.items.map(\.isMissing) == [true, true])
    }

    @Test func shrinksBeforeLeavingOut() {
        let line = ShelfLine(parent: tins(10), width: 250, scale: 1.85, smallest: 1)
        #expect(line.items.count == 10)
        #expect(line.scale < 1.85 && line.scale >= 1)
        #expect(width(line) * line.scale <= 250.01)
        #expect(ShelfLine(parent: tins(100), width: 250, scale: 1.85, smallest: 1).scale == 1)
    }

    @Test func endOfTheMinimum() {
        let line = ShelfLine(parent: tins(7, minimum: 4), width: 400)
        #expect(line.end(of: 4) == CGFloat(4 * 18 + 3 * 3))
        #expect(line.end(of: 8) == nil)
    }

    @Test func noWidthYet() {
        #expect(ShelfLine(parent: tins(7), width: 0).hidden == 7)
    }
}

@Suite struct PackageArtTests {
    @Test func sameColoursOnEveryLaunch() throws {
        // A changed value here means that everybody's products change their colours.
        let id = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000000"))
        #expect(PackageArt.stableHash(id) == 0x8820_1fb9_60ff_6465)
        #expect(PackageArt(shape: .tin, productId: id) == PackageArt(shape: .tin, productId: id))
    }

    @Test func productsDiffer() {
        let looks = Set((0..<200).map { _ in PackageArt(shape: .tin, productId: UUID()) })
        #expect(looks.count == PackageArt.palette(for: .tin).count)
    }
}

@Suite struct StockTextTests {
    @Test func rowLabel() throws {
        let stock: Stock = try ExampleAPI.load("stock")
        let labels = stock.parents.map { StockText.label(for: $0, locations: stock.locations) }
        #expect(labels.contains("Canned tomatoes, 7, Pantry and Cellar"))
        #expect(labels.contains("Olive oil, 1, Pantry, low, keep 2"))
    }

    @Test func minimums() {
        #expect(StockText.minimum(Minimum(value: 4, unit: .items)) == "4")
        #expect(StockText.minimum(Minimum(value: 2000, unit: .gram)) == "2 kg")
        #expect(StockText.minimum(Minimum(value: 500, unit: .millilitre)) == "500 ml")
    }

    @Test func moves() {
        func moved(_ type: StockEvent.Kind) -> String {
            var event = event(type, delta: 0)
            event.moved = StockEvent.Moved(count: 2, location: "Cellar")
            return StockText.sentence(for: event)
        }
        #expect(moved(.move) == "Moved 2 Jam to Cellar")
        #expect(moved(.undo) == "Moved 2 Jam back to Cellar")
    }

    @Test func sentences() {
        #expect(StockText.sentence(for: event(.use, delta: -1)) == "Used 1 Jam")
        #expect(StockText.sentence(for: event(.add, delta: 3)) == "Put in 3 Jam")
        #expect(StockText.sentence(for: event(.correct, delta: -2)) == "Corrected Jam by −2")
        #expect(StockText.sentence(for: event(.undo, delta: 1)) == "Undid a change: +1 Jam")
    }

    @Test func sizes() throws {
        #expect(StockText.size(Size(value: 400, unit: .gram)) == "400 g")
        #expect(StockText.size(Size(value: 1000, unit: .millilitre)) == "1 l")

        var products = try ExampleAPI.load("parent", as: ParentDetail.self).products
        #expect(StockText.totalSize(of: products) == Size(value: 2800, unit: .gram))
        products[0].info.size = nil
        #expect(StockText.totalSize(of: products) == nil)
        products[0].count = 0
        #expect(StockText.totalSize(of: products) == Size(value: 1200, unit: .gram))
    }

    @Test func brandIsNotRepeated() throws {
        var product = try ExampleAPI.load("parent", as: ParentDetail.self).products[0]
        #expect(StockText.name(of: product) == "Mutti Peeled tomatoes")
        product.displayName = "Mutti Polpa"
        #expect(StockText.name(of: product) == "Mutti Polpa")
    }
}

@Suite struct LotChoiceTests {
    @Test func earliestFirst() throws {
        var products = try ExampleAPI.load("parent", as: ParentDetail.self).products
        products[0].lots[0].expiresOn = nil
        let choices = LotChoice.all(in: products)
        #expect(choices.map { $0.lot.expiresOn?.description } == ["2027-01-15", "2027-11-30", "2028-08-29", nil])
        #expect(choices.map(\.isFirstToExpire) == [true, false, false, false])
    }
}

@Suite struct HistoryDayTests {
    @Test func groupsByLocalDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Zurich"))
        // 23:30 UTC is already the next day in Zurich.
        let dates = try ["2026-12-21T08:00:00Z", "2026-12-20T23:30:00Z", "2026-12-20T18:00:00Z"]
            .map { try Date($0, strategy: .iso8601) }
        let days = HistoryDay.days(of: dates.map { event(.use, delta: -1, at: $0) }, calendar: calendar)
        #expect(days.map(\.day.description) == ["2026-12-21", "2026-12-20"])
        #expect(days.map(\.events.count) == [2, 1])
    }

    @Test func titles() {
        let now = Date.now
        #expect(HistoryDay(day: LocalDate(now), events: []).title(now: now) == "Today")
    }

    @Test func whatCanBeUndone() {
        #expect(event(.use, delta: -1).canBeUndone)
        #expect(!event(.undo, delta: 1).canBeUndone)
        #expect(!event(.use, delta: -1, undoneBy: UUID()).canBeUndone)
    }
}

@Suite struct ProductDraftTests {
    private func product() throws -> Product { try ExampleAPI.load("parent", as: ParentDetail.self).products[0] }

    @Test func unchanged() throws {
        #expect(try !ProductDraft(product()).isChanged)
    }

    @Test func sendsOnlyChanges() throws {
        var draft = try ProductDraft(product())
        draft.name = " Whole tomatoes "
        draft.brand = ""
        draft.amount = 0.8
        draft.unit = .kilogram
        #expect(draft.update.edits == ProductInfo(name: "Whole tomatoes", size: Size(value: 800, unit: .gram)))
        #expect(draft.update.clear == [.brand])
        #expect(draft.update.reset == [])
    }

    @Test func resetWinsOverEdit() throws {
        var draft = try ProductDraft(product())
        draft.name = "Something else"
        draft.toggleReset(.name)
        #expect(draft.update == ProductUpdate(reset: [.name]))
        draft.toggleReset(.name)
        #expect(draft.update.edits.name == "Something else")
    }
}

@Suite struct MinimumDraftTests {
    @Test(arguments: [
        Minimum(value: 4, unit: .items), Minimum(value: 1500, unit: .gram), Minimum(value: 750, unit: .millilitre),
    ])
    func keepsWhatIsThere(minimum: Minimum) {
        #expect(MinimumDraft(minimum).minimum == minimum)
    }

    @Test func needsAnAmount() {
        var draft = MinimumDraft()
        #expect(draft.minimum == Minimum(value: 1, unit: .items))
        draft.unit = .litre
        #expect(draft.minimum == nil)
        draft.amount = 3
        #expect(draft.minimum == Minimum(value: 3000, unit: .millilitre))
    }

    @Test func amountsWithCommaOrPoint() {
        #expect(AmountField.parse("2,5") == 2.5)
        #expect(AmountField.parse(" 2.5") == 2.5)
        #expect(AmountField.parse("two") == nil)
    }

    @Test func onlyFittingSizesCount() {
        let weight = Minimum(value: 1000, unit: .gram)
        #expect(weight.counts(Size(value: 500, unit: .gram)))
        #expect(!weight.counts(Size(value: 500, unit: .millilitre)))
        #expect(!weight.counts(nil))
        #expect(Minimum(value: 2, unit: .items).counts(nil))
    }
}

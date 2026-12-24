import Foundation
import SwiftUI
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
    /// The same products as in `test_products_look_the_same_as_in_the_app` on the server. A changed value here means
    /// that everybody's products change their looks.
    @Test(arguments: [
        ("00000000-0000-0000-0000-000000000000", PackageShape.tin, PackageArt("tin", "amber")),
        ("00000000-0000-0000-0000-000000000000", .box, PackageArt("flat-box", "forest")),
        ("00000000-0000-0000-0000-000000000000", .multipack, PackageArt("multipack", "multipack-vanilla")),
        ("6f1c2a9e-3b47-4d58-8e21-9a0b7c5d4e3f", .tin, PackageArt("tin", "amber")),
        ("6f1c2a9e-3b47-4d58-8e21-9a0b7c5d4e3f", .box, PackageArt("tall-box", "ochre")),
        ("6f1c2a9e-3b47-4d58-8e21-9a0b7c5d4e3f", .multipack, PackageArt("multipack", "multipack-peach")),
        ("c0a8f1d2-77e4-4b1a-9c3d-5e6f708192a3", .tin, PackageArt("tin", "teal")),
        ("c0a8f1d2-77e4-4b1a-9c3d-5e6f708192a3", .box, PackageArt("tall-box", "pasta")),
        ("c0a8f1d2-77e4-4b1a-9c3d-5e6f708192a3", .multipack, PackageArt("multipack", "multipack-strawberry")),
    ])
    func sameAsOnTheWeb(id: String, shape: PackageShape, expected: PackageArt) throws {
        #expect(try PackageArt(shape: shape, look: nil, productId: #require(UUID(uuidString: id))) == expected)
    }

    @Test func productsDiffer() {
        let looks = Set((0..<200).map { _ in PackageArt(shape: .tin, look: nil, productId: UUID()) })
        #expect(looks.count == PackageArt("tin", "teal").shape.palettes.count)
    }

    @Test func chosenLook() {
        let id = UUID()
        let ice = PackageLook(drawing: "flat-box", palette: "ice")
        #expect(PackageArt(shape: .box, look: ice, productId: id) == PackageArt("flat-box", "ice"))
        // Of another shape, or from a newer server
        for wrong in [ice, PackageLook(drawing: "tin", palette: "ice"), PackageLook(drawing: "tin", palette: "neon")] {
            #expect(PackageArt(shape: .tin, look: wrong, productId: id) == PackageArt(shape: .tin, look: nil, productId: id))
        }
        #expect(PackageShape.box.looks.count == 8, "Both drawings")
    }

    @Test func everyShapeIsDrawn() {
        // Reading the file fails if a path, a colour or a role is not understood.
        let file = PackageFile.shared
        let names = Set(PackageShape.allCases.map(\.rawValue)).subtracting(["box"]).union(["tall-box", "flat-box"])
        #expect(Set(file.shapes.keys) == names)
        for (name, shape) in file.shapes {
            #expect(shape.width > 0 && shape.height > 0, "\(name)")
            #expect(!shape.parts.isEmpty, "\(name)")
            #expect(!shape.missing.path.isEmpty, "\(name)")
            #expect(!shape.palettes.isEmpty, "\(name)")
            #expect(shape.palettes.allSatisfy { file.palettes[$0] != nil }, "\(name)")
            // With some room for the ends of lines.
            let bounds = CGRect(origin: .zero, size: shape.size).insetBy(dx: -1, dy: -1)
            #expect((shape.parts.map(\.path) + [shape.missing]).allSatisfy { bounds.contains($0.path.boundingRect) }, "\(name)")
        }
    }

    @Test func signInPageUsesWhatExists() {
        for art in SignInShelves.shelves.flatMap(\.items) {
            #expect(PackageFile.shared.shapes[art.drawing] != nil, "\(art.drawing)")
            #expect(PackageFile.shared.palettes[art.palette] != nil, "\(art.palette)")
        }
    }

    @Test func paths() throws {
        let path = try #require(Path(packagePath: "M 0 1.5 L -2 3 C 1 2 3 4 5 6 Z M 7 8 L 9 9"))
        let expected = Path { path in
            path.move(to: CGPoint(x: 0, y: 1.5))
            path.addLine(to: CGPoint(x: -2, y: 3))
            path.addCurve(to: CGPoint(x: 5, y: 6), control1: CGPoint(x: 1, y: 2), control2: CGPoint(x: 3, y: 4))
            path.closeSubpath()
            path.move(to: CGPoint(x: 7, y: 8))
            path.addLine(to: CGPoint(x: 9, y: 9))
        }
        #expect(path == expected)
    }

    @Test(arguments: ["", "L 1 2", "M 1", "M 1 2 Q 1 2 3 4", "M 1 2 3 4", "M 1,2", "M 1 2  L 3 4", "m 1 2"])
    func otherPathsAreRefused(text: String) {
        #expect(Path(packagePath: text) == nil)
    }
}

@Suite struct StockTextTests {
    @Test func rowLabel() throws {
        let stock: Stock = try ExampleAPI.load("stock")
        let labels = stock.parents.map { StockText.label(for: $0, locations: stock.locations) }
        #expect(labels.contains("Canned tomatoes, 7, Pantry and Cellar, 2 products"))
        #expect(labels.contains("Olive oil, 1, Pantry, low, keep 2"))
        #expect(stock.parents.first { $0.name == "Canned tomatoes" }.map(StockText.atHome) == "7 at home, 2 products")
        #expect(stock.parents.first { $0.name == "Olive oil" }.map(StockText.atHome) == "1 at home")
    }

    @Test func minimums() {
        #expect(StockText.minimum(Minimum(value: 4, unit: .items)) == "4")
        #expect(StockText.minimum(Minimum(value: 2000, unit: .gram)) == "2 kg")
        #expect(StockText.minimum(Minimum(value: 500, unit: .millilitre)) == "500 ml")
        #expect(StockText.minimum(Minimum(value: 12, unit: .pieces)) == "12 pieces")
        #expect(StockText.minimum(Minimum(value: 1, unit: .pieces)) == "1 piece")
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

    @Test func newDates() throws {
        let day = try #require(LocalDate("2030-05-01"))
        func dated(_ type: StockEvent.Kind, _ date: LocalDate?) -> String {
            var event = event(type, delta: 0)
            event.dated = StockEvent.Dated(count: 2, expiresOn: date)
            return StockText.sentence(for: event)
        }
        #expect(dated(.setExpiry, day) == "Set the date of 2 Jam to \(ScanText.date(day))")
        #expect(dated(.undo, day) == "Set the date of 2 Jam back to \(ScanText.date(day))")
        #expect(dated(.setExpiry, nil) == "Removed the date of 2 Jam")
        #expect(dated(.undo, nil) == "Removed the date of 2 Jam again")
    }

    @Test func newWeights() {
        func weighed(_ type: StockEvent.Kind, _ weight: Int?, count: Int = 1) -> String {
            var event = event(type, delta: 0)
            event.weighed = StockEvent.Weighed(count: count, weight: weight)
            return StockText.sentence(for: event)
        }
        #expect(weighed(.setWeight, 250) == "Changed the weight of 1 Jam to 250 g")
        #expect(weighed(.setWeight, 1250, count: 2) == "Changed the weight of 2 Jam to 1.25 kg each")
        #expect(weighed(.setWeight, nil) == "Removed the weight of 1 Jam")
        #expect(weighed(.undo, 500) == "Changed the weight of 1 Jam back to 500 g")
        #expect(weighed(.undo, nil) == "Removed the weight of 1 Jam again")
        #expect(StockText.sentence(for: event(.setWeight, delta: 0)) == "Changed the weight of Jam")
    }

    @Test func weightOfWhatWasPutInOrTakenOut() {
        func sentence(_ type: StockEvent.Kind, _ delta: Int) -> String {
            var event = event(type, delta: delta)
            event.weight = 500
            return StockText.sentence(for: event)
        }
        #expect(sentence(.add, 1) == "Put in 1 Jam, 500 g")
        #expect(sentence(.add, 2) == "Put in 2 Jam, 500 g each")
        #expect(sentence(.use, -1) == "Used 1 Jam, 500 g")
        #expect(sentence(.undo, 1) == "Undid a change: +1 Jam, 500 g")
    }

    /// What says too little without the total.
    @Test func totals() {
        var cherries = parent("Cherries", count: 2)
        cherries.total = Size(value: 980, unit: .gram)
        #expect(StockText.total(of: cherries) == nil, "Not weighed, so it is like any other")
        cherries.asksForWeight = true
        #expect(StockText.total(of: cherries) == "980 g")
        #expect(StockText.label(for: cherries, locations: []) == "Cherries, 2, 980 g")
        cherries.total = nil
        #expect(StockText.total(of: cherries) == nil)

        var eggs = parent("Eggs", count: 3)
        eggs.total = Size(value: 18, unit: .pieces)
        #expect(StockText.total(of: eggs) == "18 pieces")
    }

    @Test func notCounted() {
        func text(_ unit: Minimum.Unit, asksForWeight: Bool = false) -> String? {
            var parent = parent("Cherries", count: 3)
            parent.minimum = Minimum(value: 1000, unit: unit)
            parent.uncounted = 1
            parent.asksForWeight = asksForWeight
            return StockText.uncounted(in: parent)
        }
        #expect(text(.items) == nil)
        #expect(text(.gram) == String(localized: .stockUncountedWeight(count: 1)))
        #expect(text(.gram, asksForWeight: true) == String(localized: .stockUncountedUnweighed(count: 1)))
        #expect(text(.pieces) == String(localized: .stockUncountedPieces(count: 1)))
        let pieces = Minimum(value: 12, unit: .pieces), weight = Minimum(value: 1000, unit: .gram)
        #expect(String(localized: StockText.notCounted(weight, asksForWeight: true))
            == "Without a weight it will not count towards the minimum of 1 kg.")
        #expect(String(localized: StockText.notCounted(pieces, asksForWeight: true)).contains("12 pieces"))
        #expect(String(localized: StockText.sizeWanted(pieces, asksForWeight: false)).contains("size in pieces"))
    }

    @Test func parentLabels() throws {
        let products = try ExampleAPI.load("parent", as: ParentDetail.self).products
        #expect(String(localized: StockText.parentLabel(of: products)) == "Parent product of 2 products")
        #expect(String(localized: StockText.parentLabel(of: [products[0]])) == "Parent product of “\(StockText.name(of: products[0]))”")
        #expect(String(localized: StockText.parentLabel(of: [])) == "Parent product")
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
        #expect(StockText.size(Size(value: 1234, unit: .gram)) == "1.234 kg")
        #expect(StockText.size(Size(value: 1, unit: .pieces)) == "1 piece")
        #expect(StockText.size(Size(value: 6, unit: .pieces)) == "6 pieces")
        #expect(StockText.size(Size(value: 1200, unit: .pieces)) == "1,200 pieces")
    }

    /// Items that only differ in their weight.
    @Test func weightsOfLots() throws {
        var product = try ExampleAPI.load("parent", as: ParentDetail.self).products[0]
        func lot(_ weight: Int?, _ count: Int = 1) -> Lot {
            Lot(id: UUID(), productId: product.id, locationId: UUID(), expiresOn: nil, weight: weight, count: count)
        }
        product.info.size = nil
        product.lots = [lot(nil)]
        #expect(StockText.weight(of: product.lots[0], in: product) == nil)
        product.lots = [lot(500), lot(480, 2), lot(nil)]
        #expect(product.lots.map { StockText.weight(of: $0, in: product) } == ["500 g", "480 g each", "not weighed"])
        product.info.size = Size(value: 400, unit: .gram)
        #expect(product.lots.map { StockText.weight(of: $0, in: product) } == ["500 g", "480 g each", nil])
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
        var deleted = event(.use, delta: -1)
        deleted.parentDeleted = true
        #expect(!deleted.canBeUndone)
    }
}

@Suite struct ProductDraftTests {
    private func product() throws -> Product { try ExampleAPI.load("parent", as: ParentDetail.self).products[0] }

    @Test func unchanged() throws {
        #expect(try !ProductDraft(product()).isChanged)
    }

    @Test func sendsOnlyChanges() throws {
        var draft = try ProductDraft(product())
        draft.details.name = " Whole tomatoes "
        draft.details.brand = ""
        draft.details.size = "0,8"
        draft.details.unit = .kilogram
        #expect(draft.update.edits == ProductInfo(name: "Whole tomatoes", size: Size(value: 800, unit: .gram)))
        #expect(draft.update.clear == [.brand])
        #expect(draft.update.reset == [])
    }

    @Test func anotherParent() throws {
        let product = try product()
        var draft = ProductDraft(product)
        let request = ParentCreate(id: UUID(), name: "Peeled tomatoes", defaultLocationId: UUID())
        draft.parent = .new(request)
        #expect(draft.canSave)
        #expect(draft.parent.name == "Peeled tomatoes")
        #expect(draft.update == ProductUpdate(parentId: request.id))
        draft.parent = .existing(product.parent)
        #expect(!draft.isChanged)
    }

    @Test func backToTheDatabase() throws {
        let product = try product()
        let lookedUp = try #require(product.lookedUp)
        var draft = ProductDraft(product)
        draft.details.name = "Something else"
        #expect(draft.update == ProductUpdate(edits: ProductInfo(name: "Something else")))
        draft.details.use(.name, from: lookedUp)
        #expect(draft.details.name == "Pelati interi")
        #expect(draft.update == ProductUpdate(reset: [.name]))
    }

    @Test func emptyWithoutADatabaseEntry() throws {
        var product = try product()
        product.lookedUp = nil
        var draft = ProductDraft(product)
        draft.details.brand = " "
        #expect(draft.update == ProductUpdate(reset: [.brand]), "May still be filled in by the database later")
    }

    @Test func look() throws {
        var product = try product()
        var draft = ProductDraft(product)
        let navy = PackageLook(drawing: "tin", palette: "navy")
        draft.details.look = navy
        #expect(draft.update == ProductUpdate(edits: ProductInfo(look: navy)))
        draft.details.look = nil
        #expect(!draft.isChanged)

        product.info.look = navy
        product.editedFields.append(.look)
        draft = ProductDraft(product)
        draft.details.look = nil
        #expect(draft.update == ProductUpdate(reset: [.look]))
        draft.details.look = navy
        draft.details.shape = .jar
        #expect(draft.details.look == nil, "A jar does not have these colours")
        #expect(draft.update.edits == ProductInfo(shape: .jar))
        #expect(draft.update.reset == [.look])
    }

    @Test func untouchedSizeKeepsItsPrecision() throws {
        var product = try product()
        product.info.size = Size(value: 1234.56, unit: .gram)
        var draft = ProductDraft(product)
        #expect(!draft.isChanged)
        draft.details.name = "Other"
        #expect(draft.update.edits.size == nil)
    }

    @Test func pieces() throws {
        var draft = try ProductDraft(product())
        draft.details.unit = .pieces
        draft.details.size = "6"
        #expect(draft.update.edits.size == Size(value: 6, unit: .pieces))
        for wrong in ["6,5", "0", "10001"] {
            draft.details.size = wrong
            #expect(!draft.canSave, "\(wrong)")
        }
        #expect(ProductDetails(ProductInfo(size: Size(value: 1200, unit: .pieces))).size == "1200")
    }

    @Test func sizeHasToBeANumber() throws {
        var draft = try ProductDraft(product())
        draft.details.size = "much"
        #expect(!draft.canSave)
        draft.details.size = ""
        #expect(draft.canSave)
        #expect(draft.update.clear == [.size])
    }
}

@Suite struct MinimumDraftTests {
    @Test(arguments: [
        Minimum(value: 4, unit: .items), Minimum(value: 1500, unit: .gram), Minimum(value: 750, unit: .millilitre),
        Minimum(value: 1200, unit: .pieces),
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
        #expect(weight.counts(nil, weight: 500))
        let pieces = Minimum(value: 12, unit: .pieces)
        #expect(pieces.counts(Size(value: 6, unit: .pieces)))
        #expect(!pieces.counts(Size(value: 500, unit: .gram)))
        #expect(!pieces.counts(nil, weight: 500))
    }
}

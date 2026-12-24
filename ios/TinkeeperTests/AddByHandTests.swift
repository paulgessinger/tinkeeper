import Foundation
import Testing
@testable import Tinkeeper

@Suite struct AddByHandTests {
    private let api = FakeAPI()
    private let date = LocalDate("2027-03-12")!

    private func opened(_ start: AddByHand.Start = .search, count: Int = 1, expiresOn: LocalDate? = nil, weight: Int? = nil) -> AddByHand {
        AddByHand(api: api, start: start, count: count, expiresOn: expiresOn, weight: weight, locations: [api.pantry, api.cellar])
    }

    private func entry(_ model: AddByHand) throws -> SortEntry { try #require(model.form?.current) }
    private func summary(_ name: String) async throws -> ParentSummary {
        try #require(StockList.find(name, in: try await api.parents(matching: "")))
    }

    // MARK: Searching

    @Test func exactNameIsNotNew() {
        let parents = [api.addParent("Cherries"), api.addParent("Süßkirschen")]
        #expect(StockList.find("cherries", in: parents) == parents[0])
        #expect(StockList.find(" CHERRIES ", in: parents) == parents[0])
        #expect(StockList.find("SÜßKIRSCHEN", in: parents) == parents[1])
        #expect(StockList.find("Cherry", in: parents) == nil)
        #expect(StockList.find("Cherries, sour", in: parents) == nil)
    }

    @Test func existingLeadsToItsProducts() async throws {
        let bag = api.addProduct("Bag", code: "1", parent: "Cherries")
        let model = opened(count: 2, expiresOn: date)
        model.choose(try await summary("Cherries"))
        #expect(model.path == [.putIn])
        #expect(model.detail == nil)
        await model.loadProducts()
        #expect(model.detail?.products.map(\.id) == [bag.id])
        #expect(model.form == nil)
        // Both pages start with what the scan knows.
        #expect(model.count == 2)
        #expect(model.expiresOn == date)
    }

    @Test func existingWithoutProductsLeadsToTheForm() async throws {
        let parent = api.addParent("Cherries")
        let model = opened(count: 2, expiresOn: date)
        model.choose(parent)
        #expect(model.path == [.newProduct])
        let entry = try entry(model)
        #expect(entry.parent == .existing(parent))
        #expect(entry.isParentGiven)
        #expect(entry.scans == 2)
        #expect(entry.expiresOn == date)
        #expect(entry.locationId == api.pantry.id)
        #expect(entry.title == "Cherries")
        #expect(entry.problem == nil)
    }

    @Test func productsGoneMeanwhile() async throws {
        var parent = api.addParent("Cherries")
        parent.productCount = 1
        let model = opened()
        model.choose(parent)
        await model.loadProducts()
        #expect(model.path == [.newProduct])
        #expect(try entry(model).isParentGiven)
    }

    @Test func secondTapDoesNothing() async throws {
        let model = opened()
        model.choose(api.addParent("Cherries"))
        let form = model.form
        model.choose(api.addParent("Plums"))
        model.addNewProduct(named: "Pears")
        #expect(model.path == [.newProduct])
        #expect(model.form === form)
    }

    @Test func loadingAgain() async throws {
        api.addProduct("Bag", code: "1", parent: "Cherries")
        let model = opened()
        model.choose(try await summary("Cherries"))
        api.failures[.parent] = [.lost]
        await model.loadProducts()
        #expect(model.problem != nil)
        #expect(model.detail == nil)
        await model.loadProducts()
        #expect(model.problem == nil)
        #expect(model.detail != nil)
    }

    @Test func locationsAreLoadedIfNeeded() async throws {
        let model = AddByHand(api: api, start: .named("Cherries"), locations: [])
        let form = try #require(model.form)
        #expect(form.phase == .loading)
        await form.load()
        #expect(form.phase == .ready)
        let entry = try entry(model)
        #expect(entry.newParent.name == "Cherries")
        #expect(entry.locationId == api.pantry.id)
        #expect(entry.problem == nil)
    }

    // MARK: Known parent product

    @Test func startsWithAParentProduct() async throws {
        let empty = api.addParent("Cherries")
        #expect(opened(.parent(try await api.parent(empty.id))).root == .newProduct)

        let bag = api.addProduct("Bag", code: "1", parent: "Plums")
        let model = opened(.parent(try await api.parent(bag.parent.id)))
        #expect(model.root == .putIn)
        model.addNewProduct()
        model.addNewProduct()
        #expect(model.path == [.newProduct])
        #expect(try entry(model).parentName == "Plums")
        #expect(try entry(model).isParentGiven)
    }

    // MARK: Saving

    @Test(arguments: [FakeAPI.Call.createParent, .createProduct, .send], [true, false])
    func newProductIsSentAgainWithTheSameIds(step: FakeAPI.Call, arrived: Bool) async throws {
        let model = opened(count: 3, expiresOn: date)
        model.addNewProduct(named: "Cherries")
        let form = try #require(model.form), entry = try entry(model)
        #expect(!entry.isParentGiven)
        api.failures[step] = [arrived ? .answerLost : .lost]
        #expect(await form.save(entry) == false)
        #expect(entry.hasStarted)
        #expect(entry.event == nil)

        #expect(await form.save(entry))
        #expect(api.parentsById.values.map(\.name) == ["Cherries"])
        #expect(Set(api.parentRequests.map(\.id)).count == 1)
        #expect(Set(api.productRequests.map(\.id)).count == 1)
        #expect(Set(api.sent.map(\.id)).count == 1)
        let made = try #require(entry.product)
        #expect(made.barcodes.isEmpty)
        #expect(made.info.name == nil, "It has the name of its parent product")
        #expect(api.stockLots(of: made).map(\.count) == [3])
        #expect(api.stockLots(of: made).map(\.expiresOn) == [date])
        #expect(entry.event?.id == api.sent.first?.id)
    }

    @Test func newProductWithAWeight() async throws {
        let model = opened(count: 2)
        model.addNewProduct(named: "Cherries")
        let form = try #require(model.form), entry = try entry(model)
        entry.weight.text = "500"
        #expect(!entry.asksForWeight)
        entry.newParent.asksForWeight = true
        #expect(entry.asksForWeight)
        #expect(await form.save(entry))
        #expect(api.parentRequests[0].asksForWeight)
        let made = try #require(entry.product)
        #expect(api.sent == [.add(
            id: api.sent[0].id, productId: made.id, locationId: api.pantry.id, expiresOn: nil, weight: 500, count: 2)])
        #expect(entry.itemWeight == 500, "Still known afterwards, for the list of the scanner")
    }

    @Test func weightFromTheLabelOfAnExistingParent() async throws {
        let model = opened(weight: 345)
        model.choose(api.addParent("Ham"))
        let form = try #require(model.form), entry = try entry(model)
        #expect(entry.asksForWeight, "Even though the parent product does not ask")
        #expect(entry.itemWeight == 345)
        entry.weight.text = "350"
        #expect(await form.save(entry))
        #expect(api.lots.map(\.weight) == [350])
    }

    @Test(arguments: [true, false])
    func weightFromTheLabelOfANewParent(keeps: Bool) async throws {
        let model = opened(weight: 345)
        model.addNewProduct(named: "Ham")
        let form = try #require(model.form), entry = try entry(model)
        #expect(entry.newParent.asksForWeight)
        entry.newParent.asksForWeight = keeps
        #expect(await form.save(entry))
        #expect(api.parentRequests[0].asksForWeight == keeps)
        #expect(api.lots.map(\.weight) == [keeps ? 345 : nil])
    }

    @Test func confirmedWithUndo() async throws {
        let model = opened()
        model.addNewProduct(named: "Cherries")
        let entry = try entry(model)
        #expect(await model.form?.save(entry) == true)
        let app = AppModel(api: api), changes = StockChanges(api: api, model: app)
        changes.confirm(try #require(entry.event))
        #expect(changes.confirmation?.undoes == api.sent[0].id)
        #expect(app.stockRevision == 1)
    }

    // MARK: From the scanner

    @Test func scanOfAShopEndsAsSorted() async throws {
        api.unknown("2", .shopInternal)
        let bag = api.addProduct("Bag", code: "1", parent: "Cherries")
        let session = ScanSession(api: api)
        session.mode = .putIn
        session.scanned("2")
        await session.idle()
        session.dateRead(date)
        let row = try #require(session.rows.first)
        #expect(row.readDate == date)
        session.markAdded(AddedItems(product: bag, count: 2, weight: 500), for: row)
        #expect(session.rows.count == 1)
        #expect(row.phase == .sorted("Cherries"))
        #expect(row.parent == bag.parent)
        #expect(session.itemCount == 2)
        #expect(ScanText.weight(of: row) == "500 g each")
    }

    @Test func withoutAScanItGetsARow() async throws {
        let bag = api.addProduct("Bag", code: "1", parent: "Cherries")
        let session = ScanSession(api: api)
        session.markAdded(AddedItems(product: bag, count: 2), for: nil)
        #expect(session.rows.map(\.phase) == [.sorted("Cherries")])
        #expect(ScanText.title(of: session.rows[0]) == "Bag")
        #expect(session.itemCount == 2)
        #expect(session.unsentRows.isEmpty)
        await session.refresh(bag.parent.id)
        #expect(!api.log.contains(.lookUp), "It has no barcode")
    }

    @Test func movedAfterwards() async throws {
        let bag = api.addProduct("Bag", code: "1", parent: "Cherries")
        let session = ScanSession(api: api)
        session.markAdded(AddedItems(product: bag, count: 1), for: nil)
        await session.refresh(bag.parent.id)
        #expect(session.rows[0].parent == bag.parent)
        api.failures[.parent] = [.lost]
        await session.refresh(bag.parent.id)
        #expect(session.rows[0].parent == bag.parent)
        api.move(bag, to: api.addParent("Fruit"))
        await session.refresh(bag.parent.id)
        #expect(session.rows[0].parent == nil, "Rather no page than the wrong one")
    }

    /// "New product…" on its page led to the scanner, but the barcode was no use.
    @Test func parentChosenBeforeScanning() throws {
        let cherries = api.addParent("Cherries")
        let model = AddByHand(api: api, start: .productOf(cherries), count: 2, locations: [api.pantry])
        #expect(model.root == .search)
        #expect(model.path == [.newProduct])
        let entry = try #require(model.form?.entries.first)
        #expect(entry.parentName == "Cherries")
        #expect(entry.itemCount == 2)
    }

    @Test func scannedForAParentProduct() async throws {
        let wanted = api.addParent("Cherries"), suggested = api.addParent("Fruit")
        for code in ["8", "9"] {
            api.addWaiting(code)
            api.unknown(code, .found, info: ProductInfo(name: "Fruit"), suggested: suggested)
        }
        let model = SortingModel(
            api: api, scanned: api.inboxItems, locations: [api.pantry], parentOfFirst: wanted)
        await model.load()
        for entry in model.entries { await model.prepare(entry) }
        #expect(model.entries.map(\.parentName) == ["Cherries", "Fruit"], "Only the next one")
        #expect(model.entries.map(\.isSuggestion) == [false, true])
        #expect(model.entries.map(\.isParentGiven) == [false, false], "It can be changed")
    }

    @Test func scannedForAParentProductButKnown() async throws {
        api.addWaiting("9")
        api.addProduct("Oat drink", code: "9", parent: "Oat milk")
        let model = SortingModel(
            api: api, scanned: api.inboxItems, locations: [api.pantry], parentOfFirst: api.addParent("Cherries"))
        await model.load()
        let entry = try #require(model.current)
        await model.prepare(entry)
        #expect(entry.parentName == "Oat milk")
    }
}

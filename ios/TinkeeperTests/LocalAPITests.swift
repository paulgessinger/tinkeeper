import Foundation
import Testing
@testable import Tinkeeper

/// What the rules decide is tested in `rules/`. This is about the database, the commands, and that all pages work.
struct LocalAPITests {
    private let url = URL.temporaryDirectory.appending(path: "LocalAPITests-\(UUID())/household.sqlite")
    private let start = Date(timeIntervalSince1970: 1_798_106_400)

    /// The same database as another start of the app sees it.
    private func open(at time: Date? = nil, asking server: FakeOpenFoodFacts = FakeOpenFoodFacts()) -> LocalAPI {
        let now: @Sendable () -> Date = { [start] in time ?? start }
        let pictures = url.deletingLastPathComponent().appending(path: "pictures")
        let source = OpenFoodFacts(transport: server, pictures: pictures, now: now)
        return LocalAPI(url, firstLocations: ["Pantry", "Cellar"], source: source, now: now)
    }

    private struct Stored: Decodable, Equatable {
        struct Content: Decodable, Equatable {
            let type: String
            var name: String?
            var noMinimum: Bool?
            var asksForExpiry: Bool?
        }

        let id: UUID
        let content: Content
    }

    private func queue() throws -> [Stored] {
        try HouseholdFile(url).commands().map { try JSONDecoder.tinkeeper.decode(Stored.self, from: Data($0.utf8)) }
    }

    private func addParent(_ name: String, to api: LocalAPI) async throws -> ParentSummary {
        let location = try #require(await api.stock().locations.first)
        return try await api.createParent(ParentCreate(id: UUID(), name: name, defaultLocationId: location.id))
    }

    private func addProduct(_ name: String, code: String? = nil, to api: LocalAPI) async throws -> Product {
        let parent = try await addParent(name, to: api)
        return try await api.createProduct(
            ProductCreate(id: UUID(), parentId: parent.id, barcode: code.map { Barcode(code: $0, itemsPerScan: 6) }))
    }

    @Test func startsWithLocations() async throws {
        let api = open()
        #expect(try await api.stock().locations.map(\.name) == ["Cellar", "Pantry"])
        let user = try await api.me()
        // Not once more.
        #expect(try await open().stock().locations == api.stock().locations)
        #expect(try await open().me() == user)
        #expect(try queue().map(\.content.name) == ["Pantry", "Cellar"])
    }

    @Test func everythingIsThereAfterARestart() async throws {
        let api = open()
        let apples = try await addProduct("Apples", code: "4000000002741", to: api)
        let location = try #require(await api.stock().locations.first)
        let add = EventRequest.add(
            id: UUID(), productId: apples.id, locationId: location.id, expiresOn: LocalDate("2027-05-01"), count: 3)
        let added = try await api.send(add)
        let lot = try #require(added.lots.first)
        #expect((added.replayed, added.parent.count, lot.count) == (false, 3, 3))
        let used = try await api.send(.use(id: UUID(), lotId: lot.id, count: 1))
        let undone = try await api.send(.undo(id: UUID(), eventId: used.event.id))
        #expect(undone.parent.count == 3)

        let next = open()
        #expect(try await next.stock() == api.stock())
        #expect(try await next.products() == api.products())
        #expect(try await next.history(before: nil) == api.history(before: nil))
        let detail = try await next.parent(apples.parent.id)
        #expect(detail == (try await api.parent(apples.parent.id)))
        #expect(detail.lastEvent == undone.event)
        #expect(try await next.parents(matching: "app").map(\.id) == [apples.parent.id])
        let known = try await next.lookUp("4000000002741")
        #expect((known.status, known.product?.id, known.itemsPerScan) == (.known, apples.id, 6))
        #expect(try await next.lookUp("5449000000996").status == .unavailable)
        #expect(
            try queue().map(\.content.type)
                == ["create_location", "create_location", "create_parent", "create_product", "add", "use", "undo"])
    }

    @Test func countsAnEventOnce() async throws {
        let api = open()
        let product = try await addProduct("Eggs", to: api)
        let location = try #require(await api.stock().locations.first)
        let add = EventRequest.add(
            id: UUID(), productId: product.id, locationId: location.id, expiresOn: nil, count: 2)
        let first = try await api.send(add)
        for api in [api, open()] {
            let again = try await api.send(add)
            #expect((again.replayed, again.parent.count, again.event) == (true, 2, first.event))
        }
        #expect(try queue().count == 5)
        await #expect(throws: APIError.self) {
            try await api.send(
                .add(id: add.id, productId: product.id, locationId: location.id, expiresOn: nil, count: 3))
        }
        #expect(try await api.stock().parents.first?.count == 2)
    }

    @Test func aRefusalChangesNothing() async throws {
        let api = open()
        let eggs = try await addParent("Eggs", to: api)
        let before = try queue()
        func code(_ body: () async throws -> Any) async -> String? {
            do {
                _ = try await body()
                return nil
            } catch {
                guard case let .rejected(code, _)? = error as? APIError else { return "\(error)" }
                return code
            }
        }
        #expect(await code { try await addParent("eggs", to: api) } == "name_taken")
        #expect(await code { try await api.parent(UUID()) } == "not_found")
        #expect(await code { try await api.send(.use(id: UUID(), lotId: eggs.id, count: 1)) } == "not_found")
        #expect(try queue() == before)
        #expect(try await open().stock() == api.stock())
    }

    /// A server may get this much later, when somebody else has changed the rest.
    @Test func anEditOnlyHasWhatWasChanged() async throws {
        let api = open()
        var eggs = try await addParent("Eggs", to: api)
        func update(_ change: (inout ParentUpdate) -> Void) async throws {
            var new = ParentUpdate(
                name: eggs.name, defaultLocationId: eggs.defaultLocationId, minimum: eggs.minimum,
                asksForExpiry: eggs.asksForExpiry, asksForWeight: eggs.asksForWeight,
                asksForAmount: eggs.asksForAmount)
            change(&new)
            eggs = try await api.updateParent(eggs.id, new)
        }
        try await update { _ in }
        try await update { $0.name = "Brown eggs" }
        try await update { $0.minimum = Minimum(value: 6, unit: .items) }
        #expect(eggs.minimum?.value == 6)
        try await update { $0.minimum = nil }
        #expect((eggs.name, eggs.minimum) == ("Brown eggs", nil))
        #expect(
            try queue().dropFirst(3).map(\.content) == [
                .init(type: "edit_parent", name: "Brown eggs"), .init(type: "edit_parent"),
                .init(type: "edit_parent", noMinimum: true),
            ])
    }

    @Test func saysWhatIsWrongWithTheFile() async throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 65, count: 5000).write(to: url)
        await #expect(throws: StorageError.self) { try await open().stock() }
        // It may be possible to repair it.
        #expect(try Data(contentsOf: url).count == 5000)
    }

    @Test func historyHasPages() async throws {
        let api = open()
        let product = try await addProduct("Eggs", to: api)
        let location = try #require(await api.stock().locations.first)
        var sent: [UUID] = []
        // Most in the same second. The clock went back before the last ones.
        for number in 0..<120 {
            let id = UUID()
            sent.append(id)
            let api = number < 60 ? api : open(at: start + 60)
            _ = try await api.send(
                .add(id: id, productId: product.id, locationId: location.id, expiresOn: nil, count: 1))
        }
        var shown: [UUID] = [], before: UUID?
        repeat {
            let page = try await open().history(before: before)
            #expect(page.events.count <= 50)
            shown += page.events.map(\.id)
            before = page.nextBefore
        } while before != nil
        #expect(shown == sent.reversed())
        await #expect(throws: APIError.self) { try await api.history(before: UUID()) }
    }

    @Test func sortsOutAndDeletes() async throws {
        let api = open()
        let location = try #require(await api.stock().locations.first)
        let scans = try await [UUID(), UUID()].asyncMap { id in
            try await api.addToInbox(InboxCreate(id: id, code: "4000000002741", scans: 2))
        }
        #expect(try await Set(open().inbox()) == Set(scans))
        let product = try await addProduct("Milk", code: "4000000002741", to: api)
        let result = try await api.resolveInboxItem(
            scans[0].id, InboxResolve(eventId: UUID(), productId: product.id, locationId: location.id))
        #expect(result.parent.count == 12)
        try await api.discardInboxItem(scans[1].id)
        #expect(try await open().inbox().isEmpty)

        let drinks = try await addParent("Drinks", to: api)
        #expect(try await api.mergeParent(product.parent.id, ParentMerge(intoId: drinks.id)).count == 12)
        #expect(try await open().products() == api.products())
        #expect(try await open().products().parents.count == 1)
        let lot = try #require(await api.parent(drinks.id).products.first?.lots.first)
        _ = try await api.send(.discard(id: UUID(), lotId: lot.id, count: 12))
        try await api.deleteParent(drinks.id, productCount: 1)
        #expect(try await open().products().parents.isEmpty)
        #expect(try await open().history(before: nil).events.first?.parentDeleted == true)
    }

    @Test func editsProducts() async throws {
        let api = open()
        let milk = try await addProduct("Milk", to: api)
        let edits = ProductInfo(brand: "Emmi", size: Size(value: 1000, unit: .millilitre), shape: .carton)
        let edited = try await api.updateProduct(milk.id, ProductUpdate(edits: edits, clear: [.categories]))
        #expect((edited.info.brand, edited.info.size?.value, edited.info.shape) == ("Emmi", 1000, .carton))
        let reset = try await api.updateProduct(milk.id, ProductUpdate(reset: [.brand]))
        #expect(reset.info.brand == nil)
        let barcode = Barcode(code: "4000000002741", itemsPerScan: 1)
        #expect(try await api.addBarcode(barcode, to: milk.id).barcodes == [barcode])
        #expect(try await open().products() == api.products())
        try await api.deleteProduct(milk.id)
        #expect(try await open().products().parents.first?.products.isEmpty == true)
    }

    @Test func changesLocations() async throws {
        let api = open()
        let freezer = try await api.createLocation(Location(id: UUID(), name: "Freezer"))
        try await api.renameLocation(Location(id: freezer.id, name: "Ice box"))
        #expect(try await open().stock().locations.map(\.name) == ["Cellar", "Ice box", "Pantry"])
        try await api.deleteLocation(freezer.id)
        #expect(try await open().stock().locations.map(\.name) == ["Cellar", "Pantry"])

        let eggs = try await addParent("Eggs", to: api)
        let used = try #require(eggs.defaultLocationId)
        let error = try await #require(throws: APIError.self) { try await api.deleteLocation(used) }
        #expect(error.localizedDescription.hasPrefix("This location is in use"))
        await #expect(throws: APIError.self) { try await api.renameLocation(Location(id: used, name: "pantry")) }
        #expect(try queue().suffix(4).map(\.content.type)
            == ["create_location", "rename_location", "delete_location", "create_parent"])
    }

    @Test func erasesEverything() async throws {
        let api = open()
        _ = try await addProduct("Eggs", to: api)
        try await api.erase()
        #expect(!LocalAPI.exists(at: url))
        // What still loads must not start a new one.
        await #expect(throws: CancellationError.self) { try await api.stock() }
        #expect(!LocalAPI.exists(at: url))
        #expect(try await open().stock().parents.isEmpty)
    }

    @Test func isPartOfTheBackup() async throws {
        #expect(HouseholdFile.standard.path.hasPrefix(URL.applicationSupportDirectory.path))
        _ = try await open().stock()
        for place in [url, url.deletingLastPathComponent()] {
            #expect(try place.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == false)
        }
    }

    @Test func asksOpenFoodFactsOnce() async throws {
        let server = FakeOpenFoodFacts(.product(#"{"product_name": "Cola", "quantity": "330 ml"}"#), .notFound)
        let api = open(asking: server)
        let cola = try await api.lookUp("5449000000996")
        #expect((cola.status, cola.info?.name, cola.info?.size?.value) == (.found, "Cola", 330))
        #expect(try await api.lookUp("4000000002741").status == .notFound)
        for api in [api, open()] {
            #expect(try await api.lookUp("5449000000996") == cola)
            #expect(try await api.lookUp("4000000002741").status == .notFound)
        }
        let product = try await addProduct("Soft drinks", code: "5449000000996", to: api)
        #expect(product.info.name == "Cola")
        #expect(try await open().products() == api.products())
        #expect(await server.asked.count == 2)
    }

    @Test func asksAgainLater() async throws {
        let day: TimeInterval = 24 * 60 * 60
        let first = open(asking: FakeOpenFoodFacts(.product(#"{"product_name": "Cola"}"#), .notFound))
        _ = try await first.lookUp("5449000000996")
        _ = try await first.lookUp("4000000002741")
        // Without an answer, the old record is still good, but "not found" may have changed.
        let offline = open(at: start + 31 * day)
        #expect(try await offline.lookUp("5449000000996").info?.name == "Cola")
        #expect(try await offline.lookUp("4000000002741").status == .unavailable)
        // What has disappeared there keeps its record.
        let next = open(
            at: start + 31 * day, asking: FakeOpenFoodFacts(.notFound, .product(#"{"product_name": "Milk"}"#)))
        #expect(try await next.lookUp("5449000000996").info?.name == "Cola")
        #expect(try await next.lookUp("4000000002741").info?.name == "Milk")
    }

    @Test func showsPictures() async throws {
        let record = #"{"image_front_small_url": "https://images.openfoodfacts.org/cola.jpg"}"#
        let picture = Data([0xFF, 0xD8, 0xFF, 1])
        let api = open(asking: FakeOpenFoodFacts(.product(record), .body(picture)))
        let path = try #require(await api.lookUp("5449000000996").info?.picture)
        #expect(try await api.picture(at: path) == picture)
        #expect(try await open().picture(at: path) == picture)
        await #expect(throws: APIError.self) { try await api.picture(at: "/api/v1/pictures/4000000002741") }
    }
}

private extension Array {
    func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var result: [T] = []
        for element in self { try await result.append(transform(element)) }
        return result
    }
}

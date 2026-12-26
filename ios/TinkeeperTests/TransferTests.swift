import Foundation
import Testing
@testable import Tinkeeper

@MainActor @Suite(.serialized) struct TransferTests {
    private let start = Date(timeIntervalSince1970: 1_798_106_400)

    private func local(
        in folder: URL, locations: [String] = ["Pantry", "Cellar"],
        source: FakeOpenFoodFacts = FakeOpenFoodFacts(), at time: Date? = nil
    ) -> LocalAPI {
        let now: @Sendable () -> Date = { [start] in time ?? start }
        let off = OpenFoodFacts(transport: source, pictures: folder.appending(path: "pictures"), now: now)
        return LocalAPI(folder.appending(path: "household.sqlite"), firstLocations: locations, source: off, now: now)
    }

    private func tempFolder() -> URL {
        URL.temporaryDirectory.appending(path: "TransferTests-\(UUID())")
    }

    private func exportData(from api: LocalAPI) async throws -> Data {
        let file = tempFolder().appending(path: "export.json")
        try await api.exportHousehold(to: file)
        return try Data(contentsOf: file)
    }

    private func session(for server: SyncServer) -> Session {
        Session(token: "phone", expiresAt: .now + 1000, user: User(id: server.userId, name: "Demo", isAdmin: true))
    }

    /// Fills a household with parents, products, lots, events, an undo, a custom location, and an inbox item.
    private func populate(_ api: LocalAPI) async throws {
        let shed = try await api.createLocation(Location(id: UUID(), name: "Shed"))
        let pantry = try #require(await api.stock().locations.first { $0.name == "Pantry" })

        let pastaParent = try await api.createParent(ParentCreate(
            id: UUID(), name: "Pasta", defaultLocationId: pantry.id,
            minimum: Minimum(value: 2, unit: .items), asksForExpiry: true))
        let penne = try await api.createProduct(ProductCreate(
            id: UUID(), parentId: pastaParent.id,
            barcode: Barcode(code: "4000000002741", itemsPerScan: 1),
            edits: ProductInfo(name: "Penne", brand: "Barilla", size: Size(value: 500, unit: .gram), shape: .box)))
        let added = try await api.send(.add(
            id: UUID(), productId: penne.id, locationId: pantry.id, expiresOn: LocalDate("2027-05-01"), count: 4))
        let lot = try #require(added.lots.first)
        let used = try await api.send(.use(id: UUID(), lotId: lot.id, count: 1))
        _ = try await api.send(.undo(id: UUID(), eventId: used.event.id))
        _ = try await api.send(.use(id: UUID(), lotId: lot.id, count: 1))

        let jamParent = try await api.createParent(ParentCreate(
            id: UUID(), name: "Jam", defaultLocationId: shed.id))
        let jam = try await api.createProduct(ProductCreate(
            id: UUID(), parentId: jamParent.id,
            edits: ProductInfo(name: "Apricot jam", shape: .jar)))
        _ = try await api.send(.add(
            id: UUID(), productId: jam.id, locationId: shed.id, expiresOn: nil, count: 2))

        _ = try await api.addToInbox(InboxCreate(
            id: UUID(), code: "5449000000996", scans: 2, locationId: pantry.id, expiresOn: nil))
    }

    @Test func roundTripExportsAndImportsEverything() async throws {
        let sourceFolder = tempFolder()
        let source = local(in: sourceFolder)
        try await populate(source)

        let data = try await exportData(from: source)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["format"] as? String == "tinkeeper-household")
        #expect((json["people"] as? [Any])?.isEmpty == true, "Nameless local user is omitted")

        let targetFolder = tempFolder()
        let target = local(in: targetFolder)
        #expect(try await target.isEmpty())
        #expect(try await target.hasHistory())

        let result = try await target.importHousehold(from: data)
        #expect(result == TransferImportResult(droppedReceipts: 0, droppedReceiptLinks: 0))
        #expect(!result.droppedReceiptData)
        #expect(try await !target.isEmpty())
        #expect(try await !target.hasHistory())

        // Verify both live and after a restart from SQLite.
        for candidate in [target, local(in: targetFolder)] {
            let stock = try await candidate.stock()
            #expect(stock.locations.map(\.name) == ["Cellar", "Pantry", "Shed"])
            #expect(stock.parents.map(\.name) == ["Jam", "Pasta"])
            #expect(stock.parents.map(\.count) == [2, 3])
            #expect(stock.inboxCount == 1)

            let products = try await candidate.products()
            #expect(products.parents.map(\.parent.name) == ["Jam", "Pasta"])
            let penne = try #require(products.parents.last?.products.first)
            #expect(penne.info.name == "Penne")
            #expect(penne.info.brand == "Barilla")
            #expect(penne.info.size == Size(value: 500, unit: .gram))
            #expect(penne.barcodes == [Barcode(code: "4000000002741", itemsPerScan: 1)])
            #expect(penne.lots.first?.expiresOn == LocalDate("2027-05-01"))

            let history = try await candidate.history(before: nil)
            #expect(history.events.count == 5)
            #expect(history.events.map(\.type).sorted { $0.rawValue < $1.rawValue }
                == [.add, .add, .undo, .use, .use])

            let inbox = try await candidate.inbox()
            #expect(inbox.count == 1)
            #expect(inbox.first?.code == "5449000000996")
            #expect(inbox.first?.scans == 2)
        }
    }

    @Test func refusesImportIntoNonEmptyHousehold() async throws {
        let source = local(in: tempFolder())
        try await populate(source)
        let data = try await exportData(from: source)

        let target = local(in: tempFolder())
        let pantry = try #require(await target.stock().locations.first)
        _ = try await target.createParent(ParentCreate(id: UUID(), name: "Existing", defaultLocationId: pantry.id))
        #expect(try await !target.isEmpty())

        let error = try await #require(throws: APIError.self) {
            try await target.importHousehold(from: data)
        }
        #expect(error.code == "invalid_request")
        #expect(try await target.products().parents.map(\.parent.name) == ["Existing"])
        #expect(try await target.hasHistory())
    }

    @Test func handlesBomOversizedInvalidAndServerConnected() async throws {
        let source = local(in: tempFolder())
        try await populate(source)
        let data = try await exportData(from: source)

        // UTF-8 BOM prefix succeeds.
        let withBom = Data([0xEF, 0xBB, 0xBF]) + data
        let bomTarget = local(in: tempFolder())
        try await bomTarget.importHousehold(from: withBom)
        #expect(try await bomTarget.stock().parents.map(\.name) == ["Jam", "Pasta"])

        // Oversized file fails cleanly before parsing.
        let oversized = Data(repeating: 0x20, count: LocalAPI.maxImportBytes + 1)
        let sizeTarget = local(in: tempFolder())
        let sizeError = try await #require(throws: LocalTransferError.self) {
            try await sizeTarget.importHousehold(from: oversized)
        }
        #expect(sizeError == .tooLarge)
        #expect(try await sizeTarget.isEmpty())

        // Non-UTF-8 bytes fail cleanly.
        let badUtf8 = Data([0xFF, 0xFE, 0x00, 0x80])
        let utf8Error = try await #require(throws: LocalTransferError.self) {
            try await sizeTarget.importHousehold(from: badUtf8)
        }
        #expect(utf8Error == .notExportFile)

        // Invalid JSON fails cleanly via rules refusal.
        let invalidJson = Data("not json at all".utf8)
        let jsonError = try await #require(throws: APIError.self) {
            try await sizeTarget.importHousehold(from: invalidJson)
        }
        #expect(jsonError.code == "invalid_request")

        // Server-connected LocalAPI can export, but refuses import.
        let server = SyncServer()
        let connected = server.phone()
        let serverExport = try await exportData(from: connected)
        let parsed = try #require(JSONSerialization.jsonObject(with: serverExport) as? [String: Any])
        #expect(parsed["format"] as? String == "tinkeeper-household")
        let serverError = try await #require(throws: LocalTransferError.self) {
            try await connected.importHousehold(from: data)
        }
        #expect(serverError == .serverConnected)
    }

    @Test func connectsImportedHouseholdToEmptyServer() async throws {
        let source = local(in: tempFolder())
        try await populate(source)
        let data = try await exportData(from: source)

        let server = SyncServer()
        let phone = PhoneWithoutServer(server)
        try await phone.api.importHousehold(from: data)
        #expect(try await !phone.api.hasHistory())
        #expect(try await phone.count() == 5)

        // Prompts before sending anything, and cancelling leaves both sides untouched.
        let first = try await phone.connect(with: session(for: server))
        let (toMatch, _) = try first.matching
        #expect(toMatch.map(\.name) == ["Pantry", "Shed"])
        try await first.matchAdding()

        #expect(first.step == .withoutHistory, "\(first.problem ?? "")")
        #expect(try await server.count() == 0)
        #expect(try await server.phone("peek").stock().locations.map(\.name) == ["Cellar", "Pantry"])

        try await first.cancel()
        phone.model.connecting = nil
        #expect(!phone.isConnected)
        #expect(try await server.count() == 0)
        #expect(try await phone.count() == 5)
        #expect(try await phone.api.history(before: nil).events.count == 5)

        // Reconnecting prompts again, and confirming completes the merge cleanly.
        let connecting = try await phone.connect(with: session(for: server))
        try await connecting.matchAdding()
        #expect(connecting.step == .withoutHistory, "\(connecting.problem ?? "")")

        connecting.connectWithoutHistory()
        await connecting.settled()

        #expect(connecting.step == .finished(hasHistory: false), "\(connecting.problem ?? "")")
        #expect(phone.isConnected)
        #expect(try await (phone.count(), server.count()) == (5, 5))
        let products = try await phone.api.products()
        #expect(products.parents.map(\.parent.name) == ["Jam", "Pasta"])
        #expect(try await phone.api.inbox().map(\.code) == ["5449000000996"])
        #expect(try await phone.api.stock().locations.map(\.name) == ["Cellar", "Pantry", "Shed"])
        let state = try await phone.api.syncState()
        #expect(state.unsent == 0)
        #expect(state.refused.isEmpty)
    }

    @Test func connectsImportedHouseholdToNonEmptyServer() async throws {
        let source = local(in: tempFolder())
        try await populate(source)
        let data = try await exportData(from: source)

        let server = SyncServer()
        let theirParent = UUID(), theirProduct = UUID()
        try await server.make(.parent(ParentCreate(id: theirParent, name: "Pasta", defaultLocationId: server.pantry)))
        try await server.make(CommandContent(
            type: .createProduct, productId: theirProduct, parentId: theirParent,
            barcode: Barcode(code: "4000000002741", itemsPerScan: 1)))
        try await server.make(CommandContent(
            type: .add, productId: theirProduct, locationId: server.pantry, count: 4))

        let phone = PhoneWithoutServer(server)
        try await phone.api.importHousehold(from: data)
        #expect(try await !phone.api.hasHistory())

        // Verify begin() returns .merges (not .starts) even though queue has no product commands.
        let other = server.phone("peek")
        let serverHome = try await other.latest()
        #expect(try await phone.api.begin(at: SyncServer.url, with: serverHome) == .merges)
        try await other.close()

        let connecting = try await phone.connect(with: session(for: server))
        try await connecting.matchAdding()

        let preview = try connecting.asked
        #expect(preview.isQuestion)
        #expect(preview.same.total == 4)
        #expect(preview.other.totalAfter == 9)

        await connecting.answer(.other)
        #expect(connecting.step == .finished(hasHistory: false), "\(connecting.problem ?? "")")
        #expect(phone.isConnected)
        #expect(try await (phone.count(), server.count()) == (9, 9))
        let stock = try await phone.api.stock()
        #expect(Dictionary(uniqueKeysWithValues: stock.parents.map { ($0.name, $0.count) }) == ["Jam": 2, "Pasta": 7])
        #expect(try await phone.api.inbox().map(\.code) == ["5449000000996"])
    }

    @Test(arguments: [true, false])
    func reconnectsAfterStoppedConnectionAndImport(withStock: Bool) async throws {
        let source = local(in: tempFolder())
        let sourcePantry = try #require(await source.stock().locations.first { $0.name == "Pantry" })
        let pastaParent = try await source.createParent(
            ParentCreate(id: UUID(), name: "Pasta", defaultLocationId: sourcePantry.id))
        let penne = try await source.createProduct(ProductCreate(
            id: UUID(), parentId: pastaParent.id,
            barcode: Barcode(code: "4000000002741", itemsPerScan: 1),
            edits: ProductInfo(name: "Penne")))
        if withStock {
            _ = try await source.send(.add(
                id: UUID(), productId: penne.id, locationId: sourcePantry.id, expiresOn: nil, count: 3))
        }
        let data = try await exportData(from: source)

        // Start connecting with history, let commands arrive on the server, then stop ("Do not connect").
        let server = SyncServer()
        let phone = PhoneWithoutServer(server)
        let eggs = try await phone.addProduct("Eggs", at: "Pantry")
        let added = try await phone.putIn(2, of: eggs, at: "Pantry")
        let connecting = try await phone.connect(with: session(for: server))
        await server.fail(nil, .answerLost)
        try await connecting.matchSuggested()
        #expect(connecting.problem != nil)
        #expect(try await server.count() == 2)
        try await connecting.cancel()
        phone.model.connecting = nil

        // Empty the phone so it can import.
        let lot = try #require(added.lots.first)
        _ = try await phone.api.send(.use(id: UUID(), lotId: lot.id, count: 2))
        try await phone.api.deleteProduct(eggs.id)
        try await phone.api.deleteParent(eggs.parent.id, productCount: 0)
        #expect(try await phone.api.isEmpty())

        // Import clears the stopped connection and prepared commands while preserving prepared_ever.
        try await phone.api.importHousehold(from: data)
        #expect(try await !phone.api.hasHistory())
        #expect(try await phone.api.connection() == nil)

        // Reconnect to the same server: imported products and stock must arrive and not be silently lost.
        let next = try await phone.connect(with: session(for: server))
        if case .matching = next.step { try await next.matchSuggested() }
        _ = try next.asked
        await next.answer(.other)

        #expect(next.step == .finished(hasHistory: false), "\(next.problem ?? "")")
        #expect(phone.isConnected)
        let serverProducts = try await server.phone("check").products()
        let importedParent = try #require(serverProducts.parents.first { $0.parent.name == "Pasta" })
        #expect(importedParent.products.first?.info.name == "Penne")
        let pastaCount = importedParent.products.flatMap(\.lots).reduce(0) { $0 + $1.count }
        #expect(pastaCount == (withStock ? 3 : 0))
    }

    @Test func reportsDroppedReceiptsAndReceiptLinks() async throws {
        let source = local(in: tempFolder())
        try await populate(source)
        let data = try await exportData(from: source)

        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let parents = try #require(json["parent_products"] as? [[String: Any]])
        let pasta = try #require(parents.first { ($0["name"] as? String) == "Pasta" })
        let pastaProducts = try #require(pasta["products"] as? [[String: Any]])
        let penneId = try #require(pastaProducts.first?["id"] as? String)

        json["receipts"] = [[
            "id": UUID().uuidString.lowercased(),
            "chain": "Migros",
            "date": "2026-12-20",
            "currency": "CHF",
            "total": 450,
            "lines": [[
                "id": UUID().uuidString.lowercased(),
                "kind": "item",
                "text": "PENNE 500G",
                "amount": 450,
                "count": 1,
            ]],
        ]]
        json["receipt_links"] = [[
            "key": "migros\tpenne 500g",
            "product_id": penneId,
        ]]
        let withReceipts = try JSONSerialization.data(withJSONObject: json)

        let target = local(in: tempFolder())
        let result = try await target.importHousehold(from: withReceipts)
        #expect(result == TransferImportResult(droppedReceipts: 1, droppedReceiptLinks: 1))
        #expect(result.droppedReceiptData)
        #expect(try await target.stock().parents.map(\.name) == ["Jam", "Pasta"])
    }

    @Test func refusesImportWhileConnectionIsActive() async throws {
        let source = local(in: tempFolder())
        try await populate(source)
        let data = try await exportData(from: source)

        let target = local(in: tempFolder())
        _ = try await target.stock()
        try await target.startConnection(to: SyncServer.url)
        #expect(try await target.connection() != nil)

        let error = try await #require(throws: LocalTransferError.self) {
            try await target.importHousehold(from: data)
        }
        #expect(error == .connectingInProgress)
        #expect(try await target.isEmpty())
        #expect(try await target.hasHistory())
    }

    @Test func importingLocationsOnlyKeepsHasHistory() async throws {
        let payload: [String: Any] = [
            "format": "tinkeeper-household",
            "version": 1,
            "locations": [["name": "Pantry"], ["name": "Shed"]],
            "parent_products": [],
            "inbox": [],
            "history": [],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)

        let target = local(in: tempFolder())
        let result = try await target.importHousehold(from: data)
        #expect(!result.droppedReceiptData)
        #expect(try await target.hasHistory())
        #expect(try await target.isEmpty())
        #expect(try await target.stock().locations.map(\.name) == ["Cellar", "Pantry", "Shed"])
    }

    @Test func canUndoImportedEvent() async throws {
        let source = local(in: tempFolder())
        try await populate(source)
        let data = try await exportData(from: source)

        let target = local(in: tempFolder())
        try await target.importHousehold(from: data)

        let events = try await target.history(before: nil).events
        let jamAdd = try #require(events.first { $0.type == .add && $0.parent.name == "Jam" })
        let undone = try await target.send(.undo(id: UUID(), eventId: jamAdd.id))
        #expect(undone.event.type == .undo)
        #expect(undone.event.undoes == jamAdd.id)

        let products = try await target.products()
        let jam = try #require(products.parents.first { $0.parent.name == "Jam" })
        #expect(jam.products.flatMap(\.lots).reduce(0) { $0 + $1.count } == 0)
        #expect(try await target.history(before: nil).events.count == 6)
    }

    @Test func exportsAndReimportsMoreThanTwoThousandEvents() async throws {
        let totalEvents = 2050
        let parentId = UUID().uuidString.lowercased()
        let productId = UUID().uuidString.lowercased()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        var history: [[String: Any]] = []
        history.reserveCapacity(totalEvents)
        for index in 0..<totalEvents {
            let time = formatter.string(from: start.addingTimeInterval(Double(index)))
            history.append([
                "id": UUID().uuidString.lowercased(),
                "type": "add",
                "made_at": time,
                "arrived_at": time,
                "product_id": productId,
                "changes": [["delta": 1, "location": "Pantry"]],
            ])
        }
        let payload: [String: Any] = [
            "format": "tinkeeper-household",
            "version": 1,
            "locations": [["name": "Pantry"]],
            "parent_products": [[
                "id": parentId,
                "name": "Beans",
                "default_location": "Pantry",
                "products": [[
                    "id": productId,
                    "name": "Black beans",
                    "stock": [["count": totalEvents, "location": "Pantry"]],
                ]],
            ]],
            "inbox": [],
            "history": history,
        ]
        let seedData = try JSONSerialization.data(withJSONObject: payload)

        // Import into source, then stream-export across multiple 2,000-event pages.
        let source = local(in: tempFolder())
        try await source.importHousehold(from: seedData)
        let exported = try await exportData(from: source)

        let parsed = try #require(JSONSerialization.jsonObject(with: exported) as? [String: Any])
        #expect((parsed["history"] as? [Any])?.count == totalEvents)

        let target = local(in: tempFolder())
        try await target.importHousehold(from: exported)
        #expect(try await target.stock().parents.first?.count == totalEvents)
        let page = try await target.history(before: nil)
        #expect(page.events.count == 50)
        #expect(page.nextBefore != nil)
    }

    @Test func exportsConnectedPhoneWithUnsentChangesAndNamedPeople() async throws {
        let server = SyncServer()
        let pastaParent = UUID(), penne = UUID()
        try await server.make(.parent(ParentCreate(id: pastaParent, name: "Pasta", defaultLocationId: server.pantry)))
        try await server.make(CommandContent(
            type: .createProduct, productId: penne, parentId: pastaParent,
            edits: ProductInfo(name: "Penne")))
        try await server.make(CommandContent(
            type: .add, productId: penne, locationId: server.pantry, count: 2))

        let connected = server.phone()
        _ = try await connected.stock()

        // Go offline and record unsent local changes.
        await server.setUnreachable(true)
        let jamParent = try await connected.createParent(
            ParentCreate(id: UUID(), name: "Jam", defaultLocationId: server.pantry))
        let jam = try await connected.createProduct(
            ProductCreate(id: UUID(), parentId: jamParent.id, edits: ProductInfo(name: "Apricot jam")))
        _ = try await connected.send(.add(
            id: UUID(), productId: jam.id, locationId: server.pantry, expiresOn: nil, count: 3))
        #expect(try await connected.syncState().unsent == 3)

        let data = try await exportData(from: connected)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let people = try #require(json["people"] as? [[String: Any]])
        #expect(people.compactMap { $0["name"] as? String } == ["Demo"])
        let history = try #require(json["history"] as? [[String: Any]])
        #expect(history.count == 2)
        let demoId = server.userId.uuidString.lowercased()
        #expect(history.allSatisfy { ($0["person_id"] as? String) == demoId })
        let parents = try #require(json["parent_products"] as? [[String: Any]])
        #expect(parents.compactMap { $0["name"] as? String }.sorted() == ["Jam", "Pasta"])

        // The exported file re-imports cleanly into a standalone phone.
        let target = local(in: tempFolder())
        try await target.importHousehold(from: data)
        let stock = try await target.stock()
        #expect(Dictionary(uniqueKeysWithValues: stock.parents.map { ($0.name, $0.count) }) == ["Jam": 3, "Pasta": 2])
        #expect(try await target.history(before: nil).events.count == 2)
    }

    @Test func readsImportFileAndRejectsOversized() async throws {
        let folder = tempFolder()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let small = folder.appending(path: "small.json")
        let expected = Data(#"{"format":"tinkeeper-household","version":1}"#.utf8)
        try expected.write(to: small)
        #expect(try await LocalAPI.readImportFile(at: small) == expected)

        let big = folder.appending(path: "big.json")
        try Data(repeating: 0x20, count: LocalAPI.maxImportBytes + 1).write(to: big)
        let error = try await #require(throws: LocalTransferError.self) {
            try await LocalAPI.readImportFile(at: big)
        }
        #expect(error == .tooLarge)
    }
}

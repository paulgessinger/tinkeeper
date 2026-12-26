import Foundation
import Testing
@testable import Tinkeeper

/// How a phone gets along with its server. ``SyncServer`` stands in for it, see ``RealServerTests`` for the real one.
struct SyncTests {
    private let server = SyncServer()
    private let file = SyncServer.newFile

    private func addProduct(_ name: String, code: String? = nil, to api: LocalAPI) async throws -> Product {
        let parent = try await api.createParent(
            ParentCreate(id: UUID(), name: name, defaultLocationId: server.pantry))
        return try await api.createProduct(
            ProductCreate(id: UUID(), parentId: parent.id, barcode: code.map { Barcode(code: $0) }))
    }

    @discardableResult
    private func putIn(_ count: Int, of product: Product, on api: LocalAPI) async throws -> EventResult {
        try await api.send(.add(
            id: UUID(), productId: product.id, locationId: server.pantry, expiresOn: nil, count: count))
    }

    private func count(on api: LocalAPI) async throws -> Int {
        try await api.stock().parents.reduce(0) { $0 + $1.count }
    }

    @Test func startsWithWhatTheServerHas() async throws {
        let api = server.phone(at: file)
        #expect(try await api.stock().locations.map(\.name) == ["Cellar", "Pantry"])
        #expect(try await api.me() == User(id: server.userId, name: "Demo", isAdmin: false))
        #expect(await server.requests.map(\.hasPosition) == [false])
        // Not once more.
        _ = try await api.stock()
        #expect(await server.syncs == 1)
        try await api.sync()
        #expect(await server.requests.map(\.hasPosition) == [false, true])
    }

    @Test func thereIsNothingToShowWithoutAnAnswer() async throws {
        await server.setUnreachable(true)
        let api = server.phone(at: file)
        let error = await #expect(throws: APIError.self) { try await api.stock() }
        #expect(error?.isUnreachable == true)
        await server.setUnreachable(false)
        #expect(try await api.stock().locations.count == 2)
    }

    @Test func bothPhonesHaveTheSame() async throws {
        let one = server.phone("one", at: file), two = server.phone("two")
        let eggs = try await addProduct("Eggs", to: one)
        try await one.sync()
        try await two.sync()
        try await putIn(2, of: eggs, on: one)
        try await putIn(3, of: eggs, on: two)
        #expect(try await (count(on: one), count(on: two)) == (2, 3))
        try await one.sync()
        try await two.sync()
        try await one.sync()
        #expect(try await (count(on: one), count(on: two), server.count()) == (5, 5, 5))
        #expect(try await one.stock() == two.stock())
        #expect(try await one.products() == two.products())
        #expect(try await one.history(before: nil).events.map(\.id) == two.history(before: nil).events.map(\.id))
        #expect(try await one.syncState().unsent == 0)
        // What is stored is the same as what was shown.
        let next = server.phone("one", at: file)
        #expect(try await next.stock() == one.stock())
        #expect(try await next.history(before: nil) == one.history(before: nil))
    }

    @Test func changesWaitForAConnection() async throws {
        let api = server.phone(at: file)
        let eggs = try await addProduct("Eggs", to: api)
        await server.setUnreachable(true)
        let added = try await putIn(2, of: eggs, on: api)
        await #expect(throws: APIError.self) { try await api.sync() }
        #expect(try await api.syncState().unsent == 3)

        // The app was closed.
        let next = server.phone(at: file)
        #expect(try await count(on: next) == 2)
        #expect(try await next.parent(eggs.parent.id).lastEvent == added.event)
        await server.setUnreachable(false)
        try await next.sync()
        #expect(try await next.syncState().unsent == 0)
        #expect(try await (count(on: next), server.count()) == (2, 2))
        #expect(try await next.history(before: nil).events.map(\.id) == [added.event.id])
    }

    @Test func aLostAnswerCountsOnce() async throws {
        let api = server.phone(at: file)
        let eggs = try await addProduct("Eggs", to: api)
        try await api.sync()
        try await putIn(2, of: eggs, on: api)
        await server.fail(.answerLost)
        await #expect(throws: APIError.self) { try await api.sync() }
        #expect(try await server.count() == 2)
        #expect(try await (count(on: api), api.syncState().unsent) == (2, 1))
        // Also if the app was closed.
        let next = server.phone(at: file)
        try await next.sync()
        #expect(try await (count(on: next), server.count(), next.syncState().unsent) == (2, 2, 0))
    }

    /// A row can have been undone meanwhile, and the queue has forgotten it.
    @Test func anEventThatWasAnsweredCountsOnce() async throws {
        let api = server.phone(at: file)
        let eggs = try await addProduct("Eggs", to: api)
        let add = EventRequest.add(
            id: UUID(), productId: eggs.id, locationId: server.pantry, expiresOn: nil, count: 2)
        _ = try await api.send(add)
        try await api.sync()
        #expect(try await api.send(add).replayed)
        #expect(try await (count(on: api), api.syncState().unsent) == (2, 0))
    }

    @Test func nothingIsShownBeforeTheLastPart() async throws {
        let api = server.phone(at: file)
        let eggs = try await addProduct("Eggs", to: api)
        try await putIn(1, of: eggs, on: api)
        try await api.sync()
        let other = server.phone("other")
        for name in ["Bread", "Cheese", "Dates"] {
            try await putIn(1, of: addProduct(name, to: other), on: other)
        }
        try await other.sync()

        await server.setRowsInOnePart(2)
        await server.fail(nil, nil, .lost)
        await #expect(throws: APIError.self) { try await api.sync() }
        #expect(try await count(on: api) == 1)
        // What is changed here still shows.
        try await putIn(1, of: eggs, on: api)
        #expect(try await count(on: api) == 2)
        // Goes on where it was.
        let next = server.phone(at: file)
        let before = await server.syncs
        try await next.sync()
        #expect(await server.syncs > before + 1)
        #expect(try await (count(on: next), server.count()) == (5, 5))
        #expect(try await next.stock().parents.count == 4)
    }

    /// Every change of the pages is one that has been confirmed, and those of this phone.
    @Test func changesMadeMeanwhileStay() async throws {
        let api = server.phone(at: file)
        let eggs = try await addProduct("Eggs", to: api)
        try await api.sync()
        try await server.make(CommandContent(
            type: .add, productId: eggs.id, locationId: server.cellar, count: 10))
        await server.hold()
        let sync = Task { try await api.sync() }
        while await server.syncs < 2 { await Task.yield() }
        try await putIn(1, of: eggs, on: api)
        #expect(try await count(on: api) == 1)
        await server.release()
        try await sync.value
        #expect(try await (count(on: api), server.count(), api.syncState().unsent) == (11, 11, 0))
    }

    @Test func manyChangesTakeSeveralRequests() async throws {
        let api = server.phone(at: file)
        let eggs = try await addProduct("Eggs", to: api)
        try await api.sync()
        for _ in 0..<130 { try await putIn(1, of: eggs, on: api) }
        await server.fail(.slow(done: 3))
        try await api.sync()
        #expect(try await (server.count(), count(on: api), api.syncState().unsent) == (130, 130, 0))
        let sizes = await server.requests.map(\.commands)
        #expect(sizes.allSatisfy { $0 <= 100 })
        #expect(sizes.count { $0 > 0 } >= 3)
    }

    @Test func requestsAreNotTooLarge() async throws {
        let api = server.phone(at: file)
        for number in 0..<90 {
            _ = try await api.createParent(ParentCreate(
                id: UUID(), name: "\(number) " + String(repeating: "ä", count: 190), defaultLocationId: server.pantry))
        }
        try await api.sync()
        #expect(try await api.syncState().unsent == 0)
        #expect(await server.requests.map(\.commands).reduce(0, +) == 90)
    }

    /// Whoever asks to sync while it is running wants what happened until now, which the answer may not have.
    @Test func syncingAgainMeanwhileIsAnotherRound() async throws {
        let api = server.phone(at: file)
        _ = try await api.stock()
        await server.hold()
        let first = Task { try await api.sync() }
        while await server.syncs < 2 { await Task.yield() }
        let second = Task { try await api.sync() }
        while await !api.asksAgain { await Task.yield() }
        await server.release()
        try await first.value
        try await second.value
        #expect(await server.syncs == 3)
    }

    @Test func waitsAsLongAsTheServerSays() async throws {
        let api = server.phone(at: file)
        await server.fail(.status(429, headers: ["Retry-After": "0"]), .status(429, headers: ["Retry-After": "0"]))
        #expect(try await api.stock().locations.count == 2)
        #expect(await server.syncs == 3)
        await server.fail(.status(429, headers: ["Retry-After": "0"]), .status(429, headers: ["Retry-After": "0"]),
                          .status(429, headers: ["Retry-After": "0"]), .status(429, headers: ["Retry-After": "0"]))
        await #expect(throws: SyncError.busy(seconds: 0)) { try await api.sync() }
        await server.fail(.status(429, headers: ["Retry-After": "1"]))
        let start = ContinuousClock.now
        try await api.sync()
        #expect(ContinuousClock.now - start >= .seconds(1))
    }

    @Test func aServerThatCannotSyncIsTooOld() async throws {
        let api = server.phone(at: file)
        await server.fail(.status(404))
        await #expect(throws: SyncError.serverTooOld) { try await api.stock() }
    }

    @Test func whatTheServerDoesNotUnderstandStaysHere() async throws {
        let api = server.phone(at: file)
        let eggs = try await addProduct("Eggs", to: api)
        try await api.sync()
        try await putIn(1, of: eggs, on: api)
        try await putIn(2, of: eggs, on: api)
        try await server.make(CommandContent(
            type: .add, productId: eggs.id, locationId: server.cellar, count: 10))
        await server.fail(.tooOld(done: 1))
        await #expect(throws: SyncError.needsUpdate) { try await api.sync() }
        // What others did still arrives.
        #expect(try await (count(on: api), server.count(), api.syncState().unsent) == (13, 11, 1))
        // The server was updated.
        try await api.sync()
        #expect(try await (count(on: api), server.count(), api.syncState().unsent) == (13, 13, 0))
    }

    @Test func aRestoredBackupIsLoadedFromTheStart() async throws {
        let api = server.phone(at: file)
        let eggs = try await addProduct("Eggs", to: api)
        try await putIn(2, of: eggs, on: api)
        try await api.sync()
        await server.restoreBackup()
        try await putIn(1, of: eggs, on: api)
        await server.setRowsInOnePart(2)
        try await api.sync()
        #expect(try await (count(on: api), server.count()) == (3, 3))
        #expect(try await api.history(before: nil).events.count == 2)
    }

    /// What came after the backup is gone from the server, and so from here.
    @Test(arguments: [false, true]) func aBackupCanHaveLess(whileLoading: Bool) async throws {
        let api = server.phone(at: file)
        let eggs = try await addProduct("Eggs", to: api)
        try await putIn(2, of: eggs, on: api)
        try await api.sync()
        await server.backUp()
        let other = server.phone("other")
        try await putIn(5, of: addProduct("Bread", to: other), on: other)
        try await other.sync()
        await server.setRowsInOnePart(2)
        if whileLoading {
            await server.fail(nil, .lost)
            await #expect(throws: APIError.self) { try await api.sync() }
        } else {
            try await api.sync()
            #expect(try await count(on: api) == 7)
        }
        await server.restoreBackup()
        try await api.sync()
        for phone in [api, server.phone(at: file)] {
            #expect(try await phone.products().parents.map(\.parent.name) == ["Eggs"])
            #expect(try await count(on: phone) == 2)
            #expect(try await phone.history(before: nil).events.count == 1)
        }
    }

    @Test func anotherVersionOfTheAppGetsEverythingAgain() async throws {
        let api = server.phone(at: file)
        let eggs = try await addProduct("Eggs", to: api)
        try await putIn(2, of: eggs, on: api)
        try await api.sync()
        try await putIn(1, of: eggs, on: api)

        await server.setUnreachable(true)
        let next = server.phone(at: file, version: "2")
        #expect(try await count(on: next) == 3, "It has something to show until then")
        await server.setUnreachable(false)
        try await next.sync()
        let requests = await server.requests
        #expect(requests.dropFirst().last { !$0.hasPosition } != nil)
        #expect(try await (count(on: next), server.count(), next.syncState().unsent) == (3, 3, 0))
        #expect(try await next.history(before: nil).events.count == 2)
    }

    // MARK: Changes that are late

    /// It is done already, so there is nothing to say about it.
    @Test func whatChangesNothingIsNotInTheHistory() async throws {
        let api = server.phone(at: file)
        let eggs = try await addProduct("Eggs", to: api)
        let lot = try #require(try await putIn(1, of: eggs, on: api).lots.first)
        try await api.sync()
        _ = try await api.send(.use(id: UUID(), lotId: lot.id, count: 1))
        #expect(try await api.history(before: nil).events.count == 2)
        try await server.make(CommandContent(type: .discard, lot: LotRef(lot), count: 1))
        await server.fail(.tooOld(done: 0))
        await #expect(throws: SyncError.needsUpdate) { try await api.sync() }
        #expect(try await api.syncState().unsent == 1)
        #expect(try await api.history(before: nil).events.map(\.type) == [.discard, .add])
        #expect(try await api.parent(eggs.parent.id).lastEvent?.type == .discard)
    }

    /// Each change in the queue is resolved with what has happened since it was made, however long ago.
    @Test func anItemThatWasMovedIsFollowed() async throws {
        let api = server.phone(at: file)
        let eggs = try await addProduct("Eggs", to: api), bread = try await addProduct("Bread", to: api)
        let lot = try #require(try await putIn(1, of: eggs, on: api).lots.first)
        try await api.sync()
        _ = try await api.send(.use(id: UUID(), lotId: lot.id, count: 1))
        try await server.make(CommandContent(
            type: .move, lot: LotRef(lot), locationId: server.cellar, count: 1))
        for _ in 1...2 {
            await server.fail(.tooOld(done: 0))
            await #expect(throws: SyncError.needsUpdate) { try await api.sync() }
            #expect(try await api.parent(eggs.parent.id).parent.count == 0)
            try await putIn(1, of: bread, on: api)
        }
    }

    // MARK: Refused changes

    private func refuse(_ api: LocalAPI) async throws -> (Product, RefusedChange) {
        let eggs = try await addProduct("Eggs", code: "4000000002741", to: api)
        let lot = try #require(try await putIn(1, of: eggs, on: api).lots.first)
        try await api.sync()
        try await server.make(CommandContent(type: .discard, lot: LotRef(lot), count: 1))
        try await server.make(CommandContent(
            type: .add, productId: eggs.id, locationId: server.cellar, count: 4))
        _ = try await api.send(.use(id: UUID(), lotId: lot.id, count: 1))
        #expect(try await count(on: api) == 0)
        try await api.sync()
        return (eggs, try #require(try await api.syncState().refused.first))
    }

    @Test func aRefusedChangeIsListed() async throws {
        let api = server.phone(at: file)
        let (eggs, change) = try await refuse(api)
        #expect(try await count(on: api) == 4)
        #expect(String(localized: change.title) == "Take out 1 Eggs")
        #expect(change.reason == "There are not that many left.")
        #expect(change.parentId == eggs.parent.id)
        #expect(try await api.syncState().unsent == 0)
        // Also after a restart, until somebody has seen to it.
        let next = server.phone(at: file)
        #expect(try await next.syncState().refused == [change])
        try await next.forget([change])
        #expect(try await next.syncState().refused.isEmpty)
    }

    @Test func anotherItemCanBeTaken() async throws {
        let api = server.phone(at: file)
        let (eggs, change) = try await refuse(api)
        let lot = try #require(await api.parent(eggs.parent.id).products.first?.lots.first)
        let result = try await api.perform(change, with: lot)
        #expect(result?.event.delta == -1)
        #expect(try await api.syncState().refused.isEmpty)
        try await api.sync()
        #expect(try await (count(on: api), server.count()) == (3, 3))
    }

    @Test func theRestStaysInTheList() async throws {
        let api = server.phone(at: file)
        let eggs = try await addProduct("Eggs", to: api)
        let lot = try #require(try await putIn(3, of: eggs, on: api).lots.first)
        try await api.sync()
        try await server.make(CommandContent(type: .discard, lot: LotRef(lot), count: 3))
        try await server.make(CommandContent(
            type: .add, productId: eggs.id, locationId: server.cellar, count: 2))
        _ = try await api.send(.use(id: UUID(), lotId: lot.id, count: 3))
        try await api.sync()
        let change = try #require(try await api.syncState().refused.first)
        let other = try #require(await api.parent(eggs.parent.id).products.first?.lots.first)
        #expect(try await api.perform(change, with: other)?.event.delta == -2)
        #expect(try await api.syncState().refused.map(\.removal?.count) == [1])
    }

    @Test func whatIsPutIntoADeletedProductIsSortedOutAgain() async throws {
        let api = server.phone(at: file)
        let eggs = try await addProduct("Eggs", code: "4000000002741", to: api)
        try await api.sync()
        try await server.make(CommandContent(type: .deleteProduct, productId: eggs.id))
        try await putIn(3, of: eggs, on: api)
        try await api.sync()
        let change = try #require(try await api.syncState().refused.first)
        #expect(change.reason == "This does not exist any more.")
        #expect(change.removal == nil)
        try await api.sortOut(change)
        #expect(try await api.inbox().map(\.scans) == [3])
        #expect(try await api.syncState().refused.isEmpty)
    }

    // MARK: Locations

    @Test func aBarcodeStandsForAnotherNumberMeanwhile() async throws {
        let one = server.phone("one", at: file), two = server.phone("two")
        let code = "4000000002741"
        let eggs = try await addProduct("Eggs", code: code, to: one)
        _ = try await one.addBarcode(Barcode(code: code, itemsPerScan: 6), to: eggs.id)
        let scan = try await one.addToInbox(InboxCreate(id: UUID(), code: code, scans: 2))
        try await one.sync()
        try await two.sync()
        _ = try await one.addBarcode(Barcode(code: code, itemsPerScan: 1), to: eggs.id)
        try await one.sync()
        _ = try await two.resolveInboxItem(
            scan.id, InboxResolve(eventId: UUID(), productId: eggs.id, locationId: server.pantry))
        #expect(try await count(on: two) == 12)
        try await two.sync()
        #expect(try await (count(on: two), server.count()) == (12, 12))
    }

    @Test func locationsAreChangedWithoutAConnection() async throws {
        let api = server.phone(at: file)
        _ = try await api.stock()
        await server.setUnreachable(true)
        let attic = try await api.createLocation(Location(id: UUID(), name: "Attic"))
        try await api.renameLocation(Location(id: server.pantry, name: "Larder"))
        try await api.deleteLocation(server.cellar)
        #expect(try await api.stock().locations.map(\.name) == ["Attic", "Larder"])
        #expect(try await api.syncState().unsent == 3)

        // The app was closed.
        let next = server.phone(at: file)
        #expect(try await next.stock().locations.map(\.name) == ["Attic", "Larder"])
        await server.setUnreachable(false)
        try await next.sync()
        #expect(try await next.syncState() == SyncState(syncedAt: next.syncState().syncedAt))
        let other = server.phone("two")
        #expect(try await other.stock().locations == next.stock().locations)
        #expect(try await other.stock().locations.first == attic)
    }

    /// They say what it was about, also if this phone shows something else by now.
    @Test func locationsThatAreRefused() async throws {
        let api = server.phone(at: file)
        _ = try await api.stock()
        await server.setUnreachable(true)
        try await api.renameLocation(Location(id: server.cellar, name: "Attic"))
        try await api.deleteLocation(server.pantry)
        await server.setUnreachable(false)
        let attic = UUID()
        try await server.make(CommandContent(type: .createLocation, locationId: attic, name: "Attic"))
        try await server.make(CommandContent(type: .deleteLocation, locationId: attic))
        try await server.make(CommandContent(type: .createLocation, locationId: UUID(), name: "attic"))
        try await api.sync()
        let taken = try #require(try await api.syncState().refused.first)
        #expect(String(localized: taken.title) == "Rename “Cellar” to “Attic”")
        #expect(taken.reason == "This name exists already.")
        #expect(taken.removal == nil && taken.inboxItem == nil)
        #expect(try await api.stock().locations.map(\.name) == ["attic", "Cellar"])
        #expect(try await api.syncState().refused.count == 1)
    }

    @Test func theLastLocationStays() async throws {
        let api = server.phone(at: file)
        _ = try await api.stock()
        await server.setUnreachable(true)
        try await api.deleteLocation(server.pantry)
        let alone = await #expect(throws: APIError.self) { try await api.deleteLocation(server.cellar) }
        #expect(alone?.localizedDescription == "This is the only location, and one has to stay.")
        await server.setUnreachable(false)
        try await server.make(CommandContent(type: .deleteLocation, locationId: server.cellar))
        try await api.sync()
        let change = try #require(try await api.syncState().refused.first)
        #expect(String(localized: change.title) == "Delete “Pantry”")
        #expect(change.reason == "This is the only location, and one has to stay.")
        #expect(try await api.stock().locations.map(\.name) == ["Pantry"])
    }

    @Test func whatIsPutIntoADeletedLocation() async throws {
        let api = server.phone(at: file)
        let eggs = try await addProduct("Eggs", code: "4000000002741", to: api)
        let lot = try #require(try await putIn(1, of: eggs, on: api).lots.first)
        try await api.sync()
        try await server.make(CommandContent(type: .deleteLocation, locationId: server.cellar))
        _ = try await api.send(.move(id: UUID(), lotId: lot.id, locationId: server.cellar, count: 1))
        _ = try await api.send(.add(
            id: UUID(), productId: eggs.id, locationId: server.cellar, expiresOn: nil, count: 2))
        try await api.sync()
        let refused = try await api.syncState().refused
        #expect(refused.map { String(localized: $0.title) } == ["Move 1 Eggs to Cellar", "Put in 2 Eggs"])
        #expect(refused.map(\.reason) == Array(repeating: "The location does not exist any more.", count: 2))
        #expect(try await count(on: api) == 1)
        try await api.sortOut(try #require(refused.last))
        #expect(try await api.inbox().map(\.scans) == [2])
    }

    // MARK: Barcodes

    private let found = """
        {"code": "4000000002741", "status": "found", "items_per_scan": 1, "product": null,
         "info": {"name": "Eggs", "shape": "tray"}, "suggested_parent": null}
        """

    @Test func theServerIsAskedForNewBarcodes() async throws {
        await server.answer("4000000002741", found)
        let api = server.phone(at: file)
        let lookup = try await api.lookUp("4000000002741")
        #expect((lookup.status, lookup.info?.name, lookup.info?.shape) == (.found, "Eggs", .tray))
        // Also known later without a connection, here and in the inbox.
        await server.setUnreachable(true)
        let next = server.phone(at: file)
        #expect(try await next.lookUp("4000000002741").info?.name == "Eggs")
        #expect(try await next.addToInbox(InboxCreate(id: UUID(), code: "4000000002741", scans: 1)).info?.name == "Eggs")
    }

    @Test func barcodesAreAskedForOnceThereIsAConnection() async throws {
        await server.answer("4000000002741", found)
        let api = server.phone(at: file)
        _ = try await api.stock()
        await server.setUnreachable(true)
        #expect(try await api.lookUp("4000000002741").status == .unavailable)
        let asked = await server.requests.count
        #expect(try await api.lookUp("4000000002741").status == .unavailable)
        #expect(await server.requests.count == asked, "The next scans do not wait for it")
        _ = try await api.addToInbox(InboxCreate(id: UUID(), code: "4000000002741", scans: 1))
        await server.setUnreachable(false)
        try await api.sync()
        #expect(try await api.inbox().map(\.info?.name) == ["Eggs"])
    }

    /// Somebody else has added it, and this phone does not know yet.
    @Test func aBarcodeThatTheServerKnowsIsSyncedFirst() async throws {
        let api = server.phone("one"), other = server.phone("two")
        _ = try await api.stock()
        let eggs = try await addProduct("Eggs", code: "4000000002741", to: other)
        try await other.sync()
        await server.answer("4000000002741", """
            {"code": "4000000002741", "status": "known", "items_per_scan": 1, "product": null, "info": null,
             "suggested_parent": null}
            """)
        let lookup = try await api.lookUp("4000000002741")
        #expect((lookup.status, lookup.product?.id) == (.known, eggs.id))
    }
}

@MainActor @Suite struct SyncingTests {
    private let server = SyncServer()

    private func signIn() throws -> (AppModel, LocalAPI, Syncing) {
        let api = server.phone()
        let model = AppModel(api: api, server: URL(string: "https://example.org"))
        return (model, api, try #require(model.syncing))
    }

    private func until(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<300 where try await !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try await condition())
    }

    @Test func aChangeIsSentAtOnce() async throws {
        let (model, api, syncing) = try signIn()
        _ = try await api.createParent(ParentCreate(id: UUID(), name: "Eggs", defaultLocationId: server.pantry))
        try await until { syncing.state.unsent == 0 && syncing.state.syncedAt != nil }
        try await until { await server.requests.contains { $0.commands == 1 } }
        #expect(syncing.notice == nil)
        #expect(model.stockRevision > 0, "The pages load again")
    }

    @Test func saysWhatIsMissing() async throws {
        let (model, api, syncing) = try signIn()
        await server.setUnreachable(true)
        await syncing.sync()
        #expect(syncing.notice == nil, "The page says why there is nothing")
        await server.setUnreachable(false)
        await syncing.sync()
        let date = try #require(syncing.state.syncedAt)

        await server.setUnreachable(true)
        _ = try await api.createParent(ParentCreate(id: UUID(), name: "Eggs", defaultLocationId: server.pantry))
        await syncing.sync()
        #expect(syncing.notice == .old(date, isOffline: true, unsent: 1))
        await server.setUnreachable(false)
        await server.fail(.status(404))
        await syncing.sync()
        guard case let .problem(text, unsent: 1)? = syncing.notice else { Issue.record("Should say so"); return }
        #expect(text.contains("too old"))
        await syncing.sync()
        #expect(syncing.notice == nil)
        #expect(model.api != nil)
    }

    /// It stays if the server has not deleted it.
    @Test func aRefusedDeletionBringsItBack() async throws {
        let (model, api, syncing) = try signIn()
        let eggs = try await api.createParent(
            ParentCreate(id: UUID(), name: "Eggs", defaultLocationId: server.pantry))
        let product = try await api.createProduct(ProductCreate(id: UUID(), parentId: eggs.id))
        try await api.sync()
        try await server.make(CommandContent(
            type: .add, productId: product.id, locationId: server.pantry, count: 1))
        let changes = StockChanges(api: api, model: model)
        #expect(await changes.delete([Deletable(product)]) == [])
        #expect(changes.deletedProducts == [product.id])
        try await until { syncing.state.refused.count == 1 }
        changes.bringBack(syncing.state.refused)
        #expect(changes.deletedProducts.isEmpty)
        #expect(try await api.stock().parents.first?.count == 1)
    }

    @Test func anEndedSessionLeadsToSigningIn() async throws {
        let (model, _, syncing) = try signIn()
        await server.fail(.status(401, code: "not_signed_in"))
        await syncing.sync()
        #expect(model.api == nil)
        #expect(model.syncing == nil)
        #expect(model.signInNotice != nil)
    }
}

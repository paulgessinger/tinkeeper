import Foundation
import Testing
@testable import Tinkeeper

/// An iPhone with a household and without a server, which can be started again at any time.
@MainActor final class PhoneWithoutServer {
    let folder: URL, household: URL, stores: URL
    let secrets = MemorySecrets()
    let transport: any HTTPTransport
    private(set) var store: SessionStore
    private(set) var model: AppModel

    init(_ transport: any HTTPTransport, locations: [String] = ["Pantry", "Cellar"], source: OpenFoodFacts? = nil) {
        folder = .temporaryDirectory.appending(path: "ConnectingTests-\(UUID())")
        (household, stores) = (folder.appending(path: "household/household.sqlite"), folder.appending(path: "local"))
        self.transport = transport
        store = SessionStore(keychain: secrets, defaults: UserDefaults(suiteName: "ConnectingTests.\(UUID())")!)
        let source = source ?? OpenFoodFacts(transport: FakeOpenFoodFacts(), pictures: folder.appending(path: "pictures"))
        let api = LocalAPI(household, firstLocations: locations, source: source)
        model = AppModel(
            api: api, store: store, local: .withoutServer(in: stores), stores: stores, transport: transport)
    }

    /// Ends the app and starts it again.
    func restart(now: Date = .now) async {
        await model.connecting?.close()
        try? await (model.api as? LocalAPI)?.close()
        model.syncing?.stop()
        model = AppModel.restored(from: store, household: household, stores: stores, transport: transport, now: now)
    }

    var api: LocalAPI { get throws { try #require(model.api as? LocalAPI) } }
    var isConnected: Bool { (model.api as? LocalAPI)?.isAlone == false }
    var hasHousehold: Bool { FileManager.default.fileExists(atPath: household.path) }

    /// Opens the page and signs in, unless that is done.
    func connect(to server: URL = SyncServer.url, with session: Session) async throws -> Connecting {
        model.connect()
        let connecting = try #require(model.connecting)
        if connecting.step == .signingIn {
            try await connecting.signedIn(to: server, with: session)
        } else {
            connecting.goOn()
        }
        await connecting.settled()
        return connecting
    }

    /// "Later"
    func leave() async {
        await model.connecting?.close()
        model.connecting = nil
    }

    func addProduct(_ name: String, code: String? = nil, at location: String? = nil) async throws -> Product {
        let locations = try await api.stock().locations
        let place = try #require(locations.first { $0.name == location } ?? locations.last)
        let parent = try await api.createParent(ParentCreate(id: UUID(), name: name, defaultLocationId: place.id))
        return try await api.createProduct(
            ProductCreate(id: UUID(), parentId: parent.id, barcode: code.map { Barcode(code: $0) }))
    }

    @discardableResult
    func putIn(_ count: Int, of product: Product, at location: String? = nil) async throws -> EventResult {
        let locations = try await api.stock().locations
        let place = try #require(locations.first { $0.name == location } ?? locations.last)
        return try await api.send(.add(
            id: UUID(), productId: product.id, locationId: place.id, expiresOn: nil, count: count))
    }

    func count() async throws -> Int { try await api.stock().parents.reduce(0) { $0 + $1.count } }
}

extension Connecting {
    /// Until it needs somebody.
    func settled() async { while isBusy { try? await Task.sleep(for: .milliseconds(2)) } }

    /// As the page suggests, or everything that is left to this one
    func matchSuggested(orTo fallback: String? = nil) async throws {
        let (from, to) = try matching
        match(Dictionary(uniqueKeysWithValues: from.compactMap { place in
            (place.same ?? to.first { $0.name == fallback }?.id).map { (place.id, $0) }
        }))
        await settled()
    }

    /// Everything that the server has, and the rest is added there.
    func matchAdding() async throws {
        match(Dictionary(uniqueKeysWithValues: try matching.0.map { ($0.id, $0.same ?? $0.id) }))
        await settled()
    }

    var matching: ([PlaceToMatch], [Location]) {
        get throws {
            guard case let .matching(from, to) = step else { throw Unexpected(step: step, problem: problem) }
            return (from, to)
        }
    }

    var shortfall: Shortfall {
        get throws {
            guard case let .incomplete(shortfall) = step else { throw Unexpected(step: step, problem: problem) }
            return shortfall
        }
    }

    struct Unexpected: Error {
        let step: Step
        let problem: String?
    }
}

/// ``RealServerTests`` have more of it, with a real server.
@MainActor @Suite(.serialized) struct ConnectingTests {
    private let server = SyncServer()
    private let phone: PhoneWithoutServer

    init() { phone = PhoneWithoutServer(server) }

    private var session: Session { session(server.userId) }

    private func session(_ user: UUID, token: String = "phone") -> Session {
        Session(token: token, expiresAt: .now + 1000, user: User(id: user, name: "Demo", isAdmin: true))
    }

    @Test func takesEverythingAlong() async throws {
        let eggs = try await phone.addProduct("Eggs", at: "Cellar")
        try await phone.putIn(3, of: eggs, at: "Cellar")
        let events = try await phone.api.history(before: nil).events.map(\.id)

        let connecting = try await phone.connect(with: session)
        guard case let .matching(from, to) = connecting.step else { return #expect(connecting.step == .loading) }
        #expect(from.map(\.name) == ["Cellar"], "The pantry was never used")
        #expect(from.first?.same == server.cellar)
        #expect(from.first?.count == 3)
        #expect(to.map(\.name) == ["Cellar", "Pantry"])
        #expect(phone.model.unfinishedServer == SyncServer.url)
        #expect(try phone.api.isAlone)
        try await connecting.matchSuggested()

        #expect(connecting.step == .finished(hasHistory: true))
        #expect(phone.model.unfinishedServer == nil)
        #expect(phone.isConnected)
        #expect(phone.model.connecting === connecting, "Still shown, to say so")
        #expect(try await (phone.count(), server.count()) == (3, 3))
        #expect(try await phone.api.history(before: nil).events.map(\.id) == events)
        #expect(try await phone.api.parent(eggs.parent.id).parent.defaultLocationId == server.cellar)
        #expect(try await phone.api.syncState().refused.isEmpty)

        // The household of before is deleted in the background.
        while phone.hasHousehold { try await Task.sleep(for: .milliseconds(2)) }
        await phone.restart()
        #expect(phone.isConnected)
        #expect(try await phone.count() == 3)
    }

    @Test func aNewHouseholdHasNothingToMatch() async throws {
        _ = try await phone.api.stock()
        // Even if there is something on the server.
        try await server.make(.parent(ParentCreate(id: UUID(), name: "Bread", defaultLocationId: server.pantry)))
        let connecting = try await phone.connect(with: session)
        #expect(connecting.step == .finished(hasHistory: true))
        #expect(try await phone.api.products().parents.map(\.parent.name) == ["Bread"])
    }

    @Test func theHouseholdStaysInUseUntilTheEnd() async throws {
        let eggs = try await phone.addProduct("Eggs")
        try await phone.putIn(2, of: eggs)
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .answerLost)
        try await connecting.matchSuggested()
        #expect(connecting.problem != nil)
        #expect(try await server.count() == 2, "It arrived, but nobody knows")
        await phone.leave()

        #expect(try phone.api.isAlone)
        try await phone.putIn(1, of: eggs)
        await phone.restart()
        #expect(try phone.api.isAlone)
        #expect(phone.model.unfinishedServer == SyncServer.url)
        #expect(try await phone.count() == 3)
        try await phone.putIn(1, of: eggs)

        let next = try await phone.connect(with: session)
        #expect(next.step == .finished(hasHistory: true), "Nobody is asked again")
        #expect(try await (phone.count(), server.count()) == (4, 4))
        #expect(try await phone.api.history(before: nil).events.count == 3)
    }

    @Test(arguments: [false, true]) func aNewLocationMeanwhileIsMatchedToo(isAdded: Bool) async throws {
        let eggs = try await phone.addProduct("Eggs")
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .answerLost)
        try await connecting.matchSuggested()
        await phone.leave()
        _ = try await phone.api.createLocation(Location(id: UUID(), name: "Shed"))
        try await phone.putIn(1, of: eggs, at: "Shed")
        let next = try await phone.connect(with: session)
        guard case let .matching(from, _) = next.step else { return #expect(next.step == .loading) }
        #expect(from.map(\.name) == ["Shed"])
        #expect(from.first?.same == nil)
        if isAdded { try await next.matchAdding() } else { try await next.matchSuggested(orTo: "Pantry") }
        #expect(next.step == .finished(hasHistory: true))
        let locations = try await locationsThere()
        #expect(locations.map(\.name) == ["Cellar", "Pantry"] + (isAdded ? ["Shed"] : []))
        let there = isAdded ? locations.last?.id : server.pantry
        #expect(try await phone.api.parent(eggs.parent.id).products.first?.lots.contains { $0.locationId == there } == true)
    }

    // MARK: Adding locations

    private func locationsThere() async throws -> [Location] { try await server.phone("other").stock().locations }

    /// Two eggs in the shed, which the server does not know
    private func connectWithShed() async throws -> Connecting {
        _ = try await phone.api.createLocation(Location(id: UUID(), name: "Shed"))
        try await phone.putIn(2, of: phone.addProduct("Eggs", at: "Shed"), at: "Shed")
        return try await phone.connect(with: session)
    }

    private func expectShed(_ connecting: Connecting, _ names: [String] = ["Cellar", "Pantry", "Shed"]) async throws {
        #expect(connecting.step == .finished(hasHistory: true), "\(connecting.problem ?? "")")
        #expect(try await locationsThere().map(\.name) == names)
        #expect(try await (phone.count(), server.count()) == (2, 2))
        #expect(try await phone.api.stock().parents.first?.locationIds.count == 1)
        #expect(try await phone.api.syncState().refused.isEmpty)
        #expect(try await phone.api.syncState().unsent == 0)
    }

    @Test func aMissingLocationIsAdded() async throws {
        let connecting = try await connectWithShed()
        #expect(try connecting.matching.0.map(\.same) == [nil])
        #expect(await server.requests.allSatisfy { $0.commands == 0 })
        try await connecting.matchAdding()
        try await expectShed(connecting)
        let shed = try #require(try await locationsThere().last?.id)
        #expect(try await phone.api.stock().parents.first?.locationIds == [shed])
    }

    /// The first request looks at what is there, and the second one adds it.
    @Test(arguments: [false, true], [false, true]) func addingIsInterrupted(hasArrived: Bool, restarts: Bool) async throws {
        let connecting = try await connectWithShed()
        await server.fail(nil, hasArrived ? .answerLost : .lost)
        try await connecting.matchAdding()
        #expect(connecting.problem != nil)
        #expect(try connecting.matching.0.map(\.name) == ["Shed"], "Nothing else has started")
        #expect(try await locationsThere().count == (hasArrived ? 3 : 2))
        guard restarts else {
            try await connecting.matchAdding()
            return try await expectShed(connecting)
        }
        await phone.restart()
        #expect(try await phone.count() == 2)
        let next = try await phone.connect(with: session)
        #expect(try (next.matching.0.first?.same != nil) == hasArrived)
        try await next.matchAdding()
        try await expectShed(next)
    }

    /// It is there although nobody here knows, and has got another name since.
    @Test func anAddedLocationIsRenamedMeanwhile() async throws {
        let connecting = try await connectWithShed()
        await server.fail(nil, .answerLost)
        try await connecting.matchAdding()
        let shed = try #require(try await locationsThere().last)
        try await server.make(CommandContent(type: .renameLocation, locationId: shed.id, name: "Hut"))
        try await connecting.matchAdding()
        try await expectShed(connecting, ["Cellar", "Hut", "Pantry"])
    }

    /// ``SyncServer`` refuses it then. The real one takes both as the same.
    @Test func somebodyElseAddsItMeanwhile() async throws {
        let connecting = try await connectWithShed()
        await server.fail(nil, .overtaken(by: CommandContent(type: .createLocation, locationId: UUID(), name: "shed")))
        try await connecting.matchAdding()
        #expect(connecting.problem == "This name exists already.")
        try await connecting.matchAdding()
        try await expectShed(connecting, ["Cellar", "Pantry", "shed"])
    }

    @Test func anAddedLocationIsDeletedInAPause() async throws {
        let connecting = try await connectWithShed()
        await server.fail(nil, nil, .lost)
        try await connecting.matchAdding()
        #expect(connecting.problem != nil)
        let shed = try #require(try await locationsThere().last)
        try await server.make(CommandContent(type: .deleteLocation, locationId: shed.id))
        await phone.restart()
        let next = try await phone.connect(with: session)
        try await next.matchAdding()
        try await expectShed(next)
    }

    /// The location stays on the server, which still has nothing in it.
    @Test(arguments: [false, true]) func notConnectingAfterAdding(hasArrived: Bool) async throws {
        let connecting = try await connectWithShed()
        await server.fail(hasArrived ? [nil, nil, .lost] : [nil, .lost])
        try await connecting.matchAdding()
        #expect(connecting.problem != nil)
        try await connecting.cancel()
        phone.model.connecting = nil
        await phone.restart()
        #expect(phone.model.unfinishedServer == nil)
        #expect(try await (phone.count(), server.count()) == (2, 0))
        #expect(try await locationsThere().count == (hasArrived ? 3 : 2))
        let next = try await phone.connect(with: session)
        // With what was prepared before, nobody is asked again.
        if case .matching = next.step { try await next.matchAdding() }
        try await expectShed(next)
    }

    /// The server has everything, but the app ends before it has noted that, or right after.
    @Test(arguments: [false, true]) func endsAroundTheEnd(isNoted: Bool) async throws {
        try await phone.putIn(2, of: phone.addProduct("Eggs"))
        let connecting = try await phone.connect(with: session)
        guard case let .matching(from, _) = connecting.step else { return #expect(connecting.step == .loading) }
        await connecting.close()
        // The same as in `Connecting.send`
        let local = LocalStore.beside(server: SyncServer.url, user: server.userId.uuidString, in: phone.stores)
        let other = server.phone(at: local.household, version: Bundle.main.version), old = try phone.api
        let places = Dictionary(uniqueKeysWithValues: from.map { ($0.id, server.cellar) })
        #expect(try await old.finishConnection(with: other.latest(), touched: [], refused: []) == .changed)
        let commands = try #require(try await old.prepare(for: other.latest(), places: places))
        #expect(try await other.take(commands))
        try await other.sync()
        if isNoted {
            let ending = try await old.finishConnection(with: other.current(), touched: other.touched(), refused: [])
            #expect(ending == .finished)
            await #expect(throws: CancellationError.self, "Nothing can be changed in it any more") {
                try await old.stock()
            }
        }
        try await other.close()
        let syncs = await server.requests.count { $0.commands > 0 }

        await phone.restart()
        #expect(phone.isConnected == isNoted)
        #expect(phone.hasHousehold == !isNoted)
        #expect(try await phone.count() == 2)
        if !isNoted {
            try await phone.putIn(1, of: phone.api.parent(phone.api.stock().parents[0].id).products[0])
            #expect(try await phone.connect(with: session).step == .finished(hasHistory: true))
            #expect(await server.requests.count { $0.commands > 0 } == syncs + 1, "Only what is new")
        }
        #expect(try await (phone.count(), server.count()) == (isNoted ? (2, 2) : (3, 3)))
        #expect(phone.model.unfinishedServer == nil)
        #expect(phone.secrets.items.keys.sorted() == [SyncServer.url.absoluteString])
    }

    /// The session cannot be stored at the end, so the next launch has to.
    @Test func theSessionIsKeptLater() async throws {
        try await phone.putIn(2, of: phone.addProduct("Eggs"))
        let connecting = try await phone.connect(with: session)
        phone.secrets.broken = [SyncServer.url.absoluteString]
        try await connecting.matchSuggested()
        #expect(phone.isConnected)
        #expect(phone.hasHousehold)
        await phone.restart()
        #expect(phone.isConnected)
        await phone.restart(now: .now + 2000)
        #expect(phone.model.api == nil, "Never the old household")
        #expect(phone.hasHousehold)
        phone.secrets.broken = []
        await phone.restart()
        #expect(phone.isConnected)
        #expect(!phone.hasHousehold)
    }

    /// The backup was made right after the end, and sessions are not part of it.
    @Test func finishedOnAnotherPhone() async throws {
        try await phone.api.startConnection(to: SyncServer.url)
        try await phone.putIn(2, of: phone.addProduct("Eggs"))
        let api = try phone.api, other = server.phone()
        func finish() async throws -> Ending {
            try await api.finishConnection(with: other.latest(), touched: [], refused: [])
        }
        #expect(try await finish() == .changed, "Not everything was prepared")
        #expect(try await api.prepare(for: other.latest(), places: [:]) == nil)
        #expect(try await finish() == .changed, "Nothing is prepared without a location")
        let cellar = try #require(await api.stock().locations.last?.id)
        let commands = try #require(try await api.prepare(for: other.latest(), places: [cellar: server.cellar]))
        let ending = try await finish()
        #expect(ending != .changed && ending != .finished, "Nothing was sent")
        _ = try await other.take(commands)
        #expect(try await finish() == .finished)
        await phone.restart()
        #expect(phone.model.api == nil)
        #expect(phone.store.server == SyncServer.url)
        #expect(!phone.hasHousehold)
    }

    @Test func cancelling() async throws {
        let eggs = try await phone.addProduct("Eggs")
        try await phone.putIn(2, of: eggs)
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .answerLost)
        try await connecting.matchSuggested()
        try await connecting.cancel()
        phone.model.connecting = nil
        #expect(phone.model.unfinishedServer == nil)
        #expect(phone.secrets.items.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: phone.stores.path) == ["no-server"])
        await phone.restart()
        #expect(phone.model.unfinishedServer == nil)
        #expect(try await phone.count() == 2)
        try await phone.putIn(1, of: eggs)
        #expect(try await phone.count() == 3)

        // Nobody else has been there, so it goes on where it was.
        #expect(try await phone.connect(with: session).step == .finished(hasHistory: true))
        #expect(try await (phone.count(), server.count()) == (3, 3))
    }

    /// Changes that were left there by an earlier session are not lost with it.
    @Test func cancellingKeepsWhatWasThereBefore() async throws {
        let local = LocalStore.beside(server: SyncServer.url, user: server.userId.uuidString, in: phone.stores)
        let earlier = server.phone(at: local.household)
        _ = try await earlier.stock()
        await server.setUnreachable(true)
        _ = try await earlier.createParent(
            ParentCreate(id: UUID(), name: "Bread", defaultLocationId: server.pantry))
        try await earlier.close()
        let connecting = try await phone.connect(with: session)
        #expect(connecting.problem != nil)
        try await connecting.cancel()
        #expect(try await server.phone(at: local.household).syncState().unsent == 1)
    }

    @Test func theSessionEndsMeanwhile() async throws {
        try await phone.putIn(2, of: phone.addProduct("Eggs"))
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .answerLost)
        try await connecting.matchSuggested()
        await server.fail(.status(401, code: "not_signed_in"))
        connecting.goOn()
        await connecting.settled()
        #expect(connecting.step == .signingIn)
        #expect(connecting.server == SyncServer.url)
        #expect(try phone.api.isAlone)
        #expect(try await phone.count() == 2)

        // Somebody else of the same household goes on with it, which has another address by now.
        await phone.restart()
        let url = try #require(URL(string: "https://new.example.org"))
        await server.fail(nil, .lost)
        _ = try await phone.connect(to: url, with: session(UUID(), token: "other"))
        await phone.restart()
        #expect(phone.model.unfinishedServer == url)
        let next = try await phone.connect(with: session)
        #expect(phone.model.server == url)
        #expect(next.step == .finished(hasHistory: true))
        #expect(try await (phone.count(), server.count()) == (2, 2))
    }

    /// Nothing has arrived there, so everything can be decided again.
    @Test func signingInSomewhereElseInstead() async throws {
        try await phone.putIn(2, of: phone.addProduct("Eggs"))
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .lost)
        try await connecting.matchSuggested()
        #expect(connecting.problem != nil)
        #expect(try await phone.api.connection()?.places.isEmpty == false)
        try await connecting.signedIn(to: SyncServer.url, with: session(UUID(), token: "other"))
        await connecting.settled()
        #expect(try await phone.api.connection()?.places.isEmpty == true)
        try await connecting.matchSuggested(orTo: "Pantry")
        #expect(try await (phone.count(), server.count()) == (2, 2))
    }

    @Test func onlyAPartArrives() async throws {
        try await phone.putIn(2, of: phone.addProduct("Eggs"))
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .slow(done: 2), .slow(done: 0))
        try await connecting.matchSuggested()
        #expect(connecting.problem == SyncError.busy(seconds: 0).localizedDescription, "Not all of it is there")
        #expect(connecting.step == .sending(.changes(2, of: 3)))
        #expect(try phone.api.isAlone)
        await phone.restart()
        #expect(try await phone.connect(with: session).step == .finished(hasHistory: true))
        #expect(try await (phone.count(), server.count()) == (2, 2))
    }

    @Test func aChosenLocationIsDeletedMeanwhile() async throws {
        try await phone.putIn(2, of: phone.addProduct("Eggs", at: "Cellar"), at: "Cellar")
        let connecting = try await phone.connect(with: session)
        try await server.make(CommandContent(type: .deleteLocation, locationId: server.cellar))
        try await connecting.matchSuggested()
        guard case let .matching(_, to) = connecting.step else { return #expect(connecting.step == .loading) }
        #expect(to.map(\.id) == [server.pantry])
        try await connecting.matchSuggested(orTo: "Pantry")
        #expect(try await server.count() == 2)
    }

    /// Eggs in the pantry and jam in the cellar
    private func addEggsAndJam() async throws -> (eggs: Product, jam: Product) {
        let eggs = try await phone.addProduct("Eggs", at: "Pantry")
        try await phone.putIn(2, of: eggs, at: "Pantry")
        let jam = try await phone.addProduct("Jam", code: "4000000002741", at: "Cellar")
        try await phone.putIn(3, of: jam, at: "Cellar")
        return (eggs, jam)
    }

    private var deletedCellar: CommandContent { CommandContent(type: .deleteLocation, locationId: server.cellar) }

    /// Days can be between the two parts.
    @Test func aMatchedLocationIsDeletedInAPause() async throws {
        let (_, jam) = try await addEggsAndJam()
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .slow(done: 3), .lost)
        try await connecting.matchSuggested()
        #expect(connecting.step == .sending(.changes(3, of: 6)))
        await phone.leave()
        try await server.make(deletedCellar)
        try await phone.putIn(1, of: jam, at: "Cellar")
        await phone.restart()

        let next = try await phone.connect(with: session)
        let (from, to) = try next.matching
        #expect(from.map(\.name) == ["Cellar"], "The pantry is still there")
        #expect(to.map(\.id) == [server.pantry])
        // Leaving here changes nothing.
        await phone.restart()
        let last = try await phone.connect(with: session)
        try await last.matchSuggested(orTo: "Pantry")
        #expect(last.step == .finished(hasHistory: true))
        #expect(try await (phone.count(), server.count()) == (6, 6))
        #expect(try await phone.api.history(before: nil).events.count == 3)
        #expect(try await phone.api.syncState().refused.isEmpty)
    }

    /// Right between looking at what is there and sending
    @Test(arguments: [false, true]) func theServerRefusesSome(isFinishedAnyway: Bool) async throws {
        let (eggs, _) = try await addEggsAndJam()
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .overtaken(by: deletedCellar))
        try await connecting.matchSuggested()
        let shortfall = try connecting.shortfall
        #expect(shortfall.refused.map(\.command.content.type) == [.createParent, .createProduct, .add])
        #expect(shortfall.refused.map(\.name) == ["Jam", "Jam", "Jam"], "The server does not know it")
        #expect(shortfall.differences.map(\.name) == ["Jam"])
        #expect(shortfall.differences.map { [$0.here, $0.there] } == [[3, 0]])
        #expect(try phone.api.isAlone)

        // The app ends before anybody has decided.
        await phone.restart()
        #expect(try phone.api.isAlone)
        #expect(phone.model.unfinishedServer == SyncServer.url)
        #expect(try await phone.count() == 5)
        try await phone.putIn(1, of: eggs, at: "Pantry")
        let next = try await phone.connect(with: session)
        #expect(next.step == .incomplete(shortfall))
        #expect(try await server.count() == 3)
        #expect(phone.hasHousehold)

        if isFinishedAnyway {
            next.finishAnyway()
            await next.settled()
            #expect(next.step == .finished(hasHistory: true, isComplete: false))
            #expect(phone.isConnected)
            #expect(try await phone.count() == 3)
            let refused = try await phone.api.syncState().refused
            #expect(refused == shortfall.refused)
            #expect(refused.last?.inboxItem?.code == "4000000002741", "It can be sorted out again")
        } else {
            try await next.cancel()
            phone.model.connecting = nil
            await phone.restart()
            #expect(phone.model.unfinishedServer == nil)
            #expect(try await phone.count() == 6)
        }
    }

    /// The counts are the same, as there is none of it.
    @Test func aRefusalWithoutStockCountsToo() async throws {
        _ = try await phone.putIn(2, of: phone.addProduct("Eggs", at: "Pantry"), at: "Pantry")
        let cellar = try #require(await phone.api.stock().locations.first { $0.name == "Cellar" })
        _ = try await phone.api.createParent(ParentCreate(id: UUID(), name: "Bread", defaultLocationId: cellar.id))
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .overtaken(by: deletedCellar))
        try await connecting.matchSuggested()
        #expect(try connecting.shortfall.refused.map(\.name) == ["Bread"])
        #expect(try connecting.shortfall.differences.isEmpty)
        #expect(phone.hasHousehold)
    }

    /// The server goes back to a backup from before that, and takes it the second time.
    @Test func aRefusalIsTakenBack() async throws {
        _ = try await addEggsAndJam()
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .slow(done: 3), .lost)
        try await connecting.matchSuggested()
        await server.backUp()
        await server.fail(nil, .overtaken(by: deletedCellar))
        // Right after the phone has looked what is there
        connecting.goOn()
        await connecting.settled()
        #expect(try connecting.shortfall.refused.count == 3)
        await server.restoreBackup()
        connecting.goOn()
        await connecting.settled()
        #expect(connecting.step == .finished(hasHistory: true))
        #expect(try await (phone.count(), server.count()) == (5, 5))
        #expect(try await phone.api.syncState().refused.isEmpty)
    }

    /// Somebody was signed in here before, and a change of that time was refused.
    @Test func anOlderRefusalDoesNotCount() async throws {
        let local = LocalStore.beside(server: SyncServer.url, user: server.userId.uuidString, in: phone.stores)
        let earlier = server.phone(at: local.household)
        _ = try await earlier.stock()
        await server.setUnreachable(true)
        _ = try await earlier.createParent(ParentCreate(id: UUID(), name: "Bread", defaultLocationId: server.cellar))
        await server.setUnreachable(false)
        try await server.make(deletedCellar)
        try await earlier.sync()
        #expect(try await earlier.syncState().refused.count == 1)
        try await earlier.close()

        try await phone.putIn(2, of: phone.addProduct("Eggs", at: "Pantry"), at: "Pantry")
        let connecting = try await phone.connect(with: session)
        try await connecting.matchSuggested()
        #expect(connecting.step == .finished(hasHistory: true))
        #expect(try await phone.api.syncState().refused.map(\.name) == ["Bread"], "Still listed")
    }

    /// While some may be on their way, their ids stay the same, or they could count twice.
    @Test func otherIdsOnlyOnceAllAreAnswered() async throws {
        let jam = try await phone.addProduct("Jam", at: "Cellar")
        for _ in 0..<110 { try await phone.putIn(1, of: jam, at: "Cellar") }
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .overtaken(by: deletedCellar), .lost)
        try await connecting.matchSuggested()
        #expect(connecting.step == .sending(.changes(100, of: 112)))
        connecting.goOn()
        await connecting.settled()
        #expect(try await phone.api.connection()?.renaming == nil)
        try await connecting.matchSuggested(orTo: "Pantry")
        #expect(try await phone.api.connection()?.renaming != nil)
        try await connecting.matchSuggested(orTo: "Pantry")
        #expect(connecting.step == .finished(hasHistory: true))
        #expect(try await (phone.count(), server.count()) == (110, 110))
    }

    /// Something else is refused after somebody has decided.
    @Test func finishingAnywayIsOnlyForWhatWasShown() async throws {
        let (eggs, _) = try await addEggsAndJam()
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .overtaken(by: deletedCellar))
        try await connecting.matchSuggested()
        let shortfall = try connecting.shortfall
        try await phone.putIn(4, of: eggs, at: "Pantry")
        await server.fail(nil, .forgetful)
        connecting.finishAnyway()
        await connecting.settled()
        let more = try connecting.shortfall
        #expect(more.refused == shortfall.refused)
        #expect(more.differences.map(\.name) == ["Eggs", "Jam"])
        #expect(phone.hasHousehold)
        connecting.finishAnyway()
        await connecting.settled()
        #expect(phone.isConnected)
    }

    /// The answer with the refusals is lost, so the phone matches the location again. The server does not take the
    /// same ids for that.
    @Test func theRefusalIsLost() async throws {
        _ = try await addEggsAndJam()
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .overtaken(by: deletedCellar, answerIsLost: true))
        try await connecting.matchSuggested()
        #expect(connecting.problem != nil)
        await phone.restart()
        let next = try await phone.connect(with: session)
        try await next.matchSuggested(orTo: "Pantry")
        let shortfall = try next.shortfall
        #expect(shortfall.differences.map(\.name) == ["Jam"])
        #expect(try await phone.count() == 5)
    }

    /// Then it has nothing, and everything can start again.
    @Test func theServerRefusesEverything() async throws {
        let jam = try await phone.addProduct("Jam", at: "Cellar")
        let added = try await phone.putIn(3, of: jam, at: "Cellar")
        _ = try await phone.api.send(.undo(id: UUID(), eventId: added.event.id))
        try await phone.putIn(2, of: jam, at: "Cellar")
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .overtaken(by: deletedCellar))
        try await connecting.matchSuggested()
        try await connecting.matchSuggested(orTo: "Pantry")
        #expect(connecting.step == .finished(hasHistory: true))
        #expect(try await (phone.count(), server.count()) == (2, 2))
        #expect(try await phone.api.history(before: nil).events.count == 3)
        #expect(try await phone.api.syncState().refused.isEmpty)
    }

    /// Nothing was refused, but it is not there.
    @Test func theServerForgetsSomething() async throws {
        let (_, jam) = try await addEggsAndJam()
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .forgetful)
        try await connecting.matchSuggested()
        #expect(connecting.step == .incomplete(Shortfall(
            refused: [], differences: [.init(productId: jam.id, name: "Jam", here: 3, there: 0)])))
        #expect(phone.hasHousehold)
        #expect(try phone.api.isAlone)
    }

    /// What they did is not a mistake.
    @Test func othersUseItMeanwhile() async throws {
        let (eggs, _) = try await addEggsAndJam()
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .slow(done: 4), .lost)
        try await connecting.matchSuggested()
        let lot = try #require(await server.phone("other").parent(eggs.parent.id).products.first?.lots.first)
        try await server.make(CommandContent(type: .use, lot: LotRef(lot), count: 1))
        connecting.goOn()
        await connecting.settled()
        #expect(connecting.step == .finished(hasHistory: true))
        #expect(try await (phone.count(), server.count()) == (4, 4))
    }

    /// It knows the first part, but not the second any more.
    @Test func theServerForgetsAPart() async throws {
        try await phone.putIn(2, of: phone.addProduct("Eggs"))
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .slow(done: 1), .lost)
        try await connecting.matchSuggested()
        await server.backUp()
        await server.fail(nil, .slow(done: 1), .lost)
        connecting.goOn()
        await connecting.settled()
        #expect(connecting.step == .sending(.changes(2, of: 3)))
        await server.restoreBackup()
        connecting.goOn()
        await connecting.settled()
        #expect(connecting.step == .finished(hasHistory: true))
        #expect(try await (phone.count(), server.count()) == (2, 2))
        #expect(try await phone.api.syncState().refused.isEmpty)
    }

    @Test func theServerGoesBackToABackup() async throws {
        await server.backUp()
        try await phone.putIn(2, of: phone.addProduct("Eggs"))
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .slow(done: 2), .lost)
        try await connecting.matchSuggested()
        #expect(connecting.problem != nil)
        await server.restoreBackup()
        connecting.goOn()
        await connecting.settled()
        try await connecting.matchSuggested()
        #expect(try await (phone.count(), server.count()) == (2, 2))
    }

    @Test func namesPicturesAndPhotos() async throws {
        let pictures = phone.folder.appending(path: "pictures")
        let jpeg = Data([0xFF, 0xD8, 0xFF, 1])
        let source = FakeOpenFoodFacts(
            .product(#"{"product_name": "Cola", "image_front_url": "https://images.openfoodfacts.org/a.jpg"}"#), .body(jpeg))
        let phone = PhoneWithoutServer(server, source: OpenFoodFacts(transport: source, pictures: pictures))
        _ = try await phone.api.lookUp("5449000000996")
        let cola = try await phone.addProduct("Cola", code: "5449000000996")
        try await phone.putIn(1, of: cola)
        let path = try #require(try await phone.api.products().parents.first?.products.first?.info.picture)
        #expect(try await phone.api.picture(at: path) == jpeg)
        PackagePhotos(directory: phone.model.local?.photos).save(
            PackagePhoto(jpeg: jpeg, likeness: 1, takenAt: .now), for: "4000000002741")

        // The server knows nothing about it.
        let connecting = try await phone.connect(with: session)
        try await connecting.matchSuggested()
        let info = try #require(try await phone.api.products().parents.first?.products.first?.info)
        #expect(info.name == "Cola")
        #expect(info.picture == path)
        #expect(PackagePhotos(directory: phone.model.local?.photos)["4000000002741"]?.jpeg == jpeg)
        #expect(FileManager.default.fileExists(atPath: pictures.appending(path: "5449000000996").path))
        // A server that has no picture
        let local = try #require(phone.model.local).household
        let api = LocalAPI(
            local, server: ServerAPI(server: SyncServer.url, token: "phone", transport: server),
            source: OpenFoodFacts(transport: FakeOpenFoodFacts(), pictures: pictures),
            now: { .now + 60 * 24 * 60 * 60 })
        #expect(try await api.picture(at: path) == jpeg)
        #expect(try await api.products().parents.first?.products.first?.info.picture == path, "Not forgotten after a month")
        // Other phones have the name.
        #expect(try await server.phone("other").products().parents.first?.products.first?.info.name == "Cola")
    }

    @Test func links() async throws {
        _ = try await phone.api.stock()
        phone.model.open(try #require(URL(string: "tinkeeper://connect?server=https://food.example.org")))
        let connecting = try #require(phone.model.connecting)
        #expect(connecting.step == .signingIn)
        #expect(connecting.server?.absoluteString == "https://food.example.org")
        // Another one while it is open
        phone.model.open(try #require(URL(string: "tinkeeper://connect?server=https://new.example.org")))
        #expect(phone.model.connecting === connecting)
        #expect(connecting.server?.absoluteString == "https://new.example.org")
        await phone.leave()

        // Not once it is on its way
        try await phone.putIn(1, of: phone.addProduct("Eggs"))
        _ = try await phone.connect(with: session)
        await phone.leave()
        phone.model.open(try #require(URL(string: "tinkeeper://connect?server=https://food.example.org")))
        #expect(phone.model.connecting?.server == SyncServer.url)
    }

    @Test func erasingForgetsTheConnection() async throws {
        try await phone.putIn(1, of: phone.addProduct("Eggs"))
        _ = try await phone.connect(with: session)
        await phone.leave()
        try await phone.model.eraseHousehold(phone.api)
        #expect(phone.model.api == nil)
        #expect(phone.model.unfinishedServer == nil)
        #expect(phone.secrets.items.isEmpty)
        #expect(!phone.hasHousehold)
        #expect(try FileManager.default.contentsOfDirectory(atPath: phone.stores.path).isEmpty)
    }
}

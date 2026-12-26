import Foundation
import Testing
@testable import Tinkeeper

extension Connecting {
    var asked: MergePreview {
        get throws {
            guard case let .asking(preview, _) = step else { throw Unexpected(step: step, problem: problem) }
            return preview
        }
    }

    func answer(_ food: Food) async {
        merge(food)
        await settled()
    }

    func again() async {
        goOn()
        await settled()
    }
}

private actor Switch: HTTPTransport {
    private var server: SyncServer

    init(_ server: SyncServer) { self.server = server }

    func use(_ server: SyncServer) { self.server = server }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) { try await server.data(for: request) }
}

/// Connecting to a household that has something in it already. `rules/tests/merge.rs` has what becomes of it.
@MainActor @Suite(.serialized) struct MergingTests {
    private let server: SyncServer
    private let transport: Switch
    private let phone: PhoneWithoutServer
    /// Of somebody who has started before
    private let theirEggs = UUID(), theirParent = UUID()

    init() {
        server = SyncServer()
        transport = Switch(server)
        phone = PhoneWithoutServer(transport)
    }

    /// The same phone with another server
    private init(_ server: SyncServer, _ other: Self) {
        (self.server, transport, phone) = (server, other.transport, other.phone)
    }

    private var session: Session {
        Session(token: "phone", expiresAt: .now + 1000, user: User(id: server.userId, name: "Demo", isAdmin: true))
    }

    /// Four eggs, which both know
    private func fillServer() async throws {
        try await server.make(.parent(ParentCreate(id: theirParent, name: "EGGS", defaultLocationId: server.pantry)))
        try await server.make(CommandContent(type: .createProduct, productId: theirEggs, parentId: theirParent))
        try await server.make(CommandContent(
            type: .add, productId: theirEggs, locationId: server.pantry, count: 4))
    }

    /// Two eggs and three jars of jam
    private func fillPhone() async throws -> (eggs: Product, jam: Product) {
        let eggs = try await phone.addProduct("Eggs", at: "Pantry")
        try await phone.putIn(2, of: eggs, at: "Pantry")
        let jam = try await phone.addProduct("Jam", code: "4000000002741", at: "Cellar")
        try await phone.putIn(3, of: jam, at: "Cellar")
        return (eggs, jam)
    }

    private func connectAndMatch() async throws -> Connecting {
        let connecting = try await phone.connect(with: session)
        try await connecting.matchSuggested(orTo: "Pantry")
        return connecting
    }

    /// By the names of the parent products
    private func counts() async throws -> [String: Int] {
        let parents = try await server.phone("other").stock().parents
        return Dictionary(uniqueKeysWithValues: parents.map { ($0.name, $0.count) })
    }

    private func expectDone(_ connecting: Connecting, _ expected: [String: Int]) async throws {
        #expect(connecting.step == .finished(hasHistory: false), "\(connecting.problem ?? "")")
        #expect(phone.isConnected)
        #expect(try await counts() == expected)
        #expect(try await phone.count() == expected.values.reduce(0, +))
        let state = try await phone.api.syncState()
        #expect(state.unsent == 0)
        #expect(state.refused.isEmpty)
    }

    private func leaveForGood(_ connecting: Connecting) async throws {
        try await connecting.cancel()
        phone.model.connecting = nil
        await phone.restart()
        #expect(phone.model.unfinishedServer == nil)
    }

    @Test(arguments: [(Food.same, 4), (.other, 6)]) func asksOnce(food: Food, eggs: Int) async throws {
        try await fillServer()
        _ = try await fillPhone()
        let connecting = try await connectAndMatch()
        let preview = try connecting.asked
        #expect(preview.isQuestion)
        #expect(preview.same.products.map(\.name) == ["EGGS", "Jam"])
        #expect(preview.same.products.map(\.origin) == [.known, .new])
        #expect(preview.same.products.map { [$0.here, $0.there, $0.after] } == [[2, 4, 4], [3, 0, 3]])
        #expect(preview.other.products.first?.after == 6)
        #expect((preview.same.total, preview.same.totalAfter, preview.other.totalAfter) == (4, 7, 9))
        #expect(await server.requests.allSatisfy { $0.commands == 0 }, "Nothing is sent before")

        // The app ends before anybody has answered.
        await phone.restart()
        let next = try await connectAndMatch()
        #expect(try next.asked == preview)
        await next.answer(food)
        try await expectDone(next, ["EGGS": eggs, "Jam": 3])
        #expect(try await phone.api.history(before: nil).events.count == (food == .same ? 2 : 3))
        await phone.restart()
        #expect(phone.isConnected)
        #expect(!phone.hasHousehold)
    }

    @Test func thereCanBeNothingToAsk() async throws {
        try await fillServer()
        try await phone.putIn(3, of: phone.addProduct("Jam"))
        let connecting = try await connectAndMatch()
        #expect(try !connecting.asked.isQuestion)
        await connecting.answer(.same)
        try await expectDone(connecting, ["EGGS": 4, "Jam": 3])
    }

    @Test func somethingChangesBeforeTheAnswer() async throws {
        try await fillServer()
        _ = try await fillPhone()
        let connecting = try await connectAndMatch()
        try await server.make(CommandContent(type: .add, productId: theirEggs, locationId: server.pantry, count: 1))
        await connecting.answer(.other)
        guard case let .asking(preview, hasChanged) = connecting.step else { return #expect(connecting.step == .loading) }
        #expect(hasChanged)
        #expect(preview.other.products.first?.after == 7)
        await connecting.answer(.other)
        try await expectDone(connecting, ["EGGS": 7, "Jam": 3])
    }

    /// The connection ends at every possible point, with and without the app, and something is put in and renamed
    /// meanwhile.
    @Test(arguments: [Food.same, .other]) func interrupted(food: Food) async throws {
        for point in 0..<8 {
            for isLostOnTheWay in [true, false] {
                let test = MergingTests()
                try await test.interrupt(food, after: point, isLostOnTheWay: isLostOnTheWay)
            }
        }
    }

    private func interrupt(_ food: Food, after point: Int, isLostOnTheWay: Bool) async throws {
        try await fillServer()
        let (eggs, jam) = try await fillPhone()
        await server.setCommandsAtOnce(1)
        let connecting = try await connectAndMatch()
        await server.fail(Array(repeating: nil, count: 1 + point) + [isLostOnTheWay ? .lost : .answerLost])
        await connecting.answer(food)
        await server.fail()
        guard !phone.isConnected else { return try await expectDone(connecting, expected(food, eggs: 2, jam: 3)) }
        await phone.restart()
        try await phone.putIn(2, of: jam, at: "Cellar")
        try await phone.putIn(1, of: eggs, at: "Pantry")
        try await rename(jam, to: "Apricot jam")
        // Still the same as those of the household
        try await rename(eggs, to: "From the farm")
        var next = try await phone.connect(with: session)
        if case .matching = next.step { next = try await connectAndMatch() }
        if case .asking = next.step { await next.answer(food) }
        try await expectDone(next, expected(food, eggs: 3, jam: 5, called: "Apricot jam"))
        let events = try await phone.api.history(before: nil).events
        #expect(events.allSatisfy { $0.type == .add }, "Nothing came twice and was corrected")
    }

    private func rename(_ product: Product, to name: String) async throws {
        let parent = try #require(await phone.api.stock().parents.first { $0.id == product.parent.id })
        _ = try await phone.api.updateParent(parent.id, ParentUpdate(
            name: name, defaultLocationId: parent.defaultLocationId, minimum: nil, asksForExpiry: false,
            asksForWeight: false, asksForAmount: false))
    }

    private func expected(_ food: Food, eggs: Int, jam: Int, called name: String = "Jam") -> [String: Int] {
        ["EGGS": food == .same ? 4 : 4 + eggs, name: jam]
    }

    /// "Do not connect" after a part was sent, and then again, also with the other answer
    @Test(arguments: [Food.same, .other], [Food.same, .other]) func connectingAgain(first: Food, second: Food) async throws {
        for done in 0..<5 {
            let test = MergingTests()
            try await test.connectAgain(first, second, done: done)
        }
    }

    private func connectAgain(_ first: Food, _ second: Food, done: Int) async throws {
        try await fillServer()
        let (_, jam) = try await fillPhone()
        let connecting = try await connectAndMatch()
        await server.fail(nil, .slow(done: done), .lost)
        await connecting.answer(first)
        await server.fail()
        #expect(phone.isConnected == (done >= (first == .same ? 3 : 4)))
        guard !phone.isConnected else { return }
        try await leaveForGood(connecting)
        let lot = try #require(await phone.api.parent(jam.parent.id).products.first?.lots.first)
        _ = try await phone.api.send(.use(id: UUID(), lotId: lot.id, count: 1))
        let next = try await connectAndMatch()
        #expect(try next.asked[second].products.allSatisfy { !$0.isUnclear })
        await next.answer(second)
        try await expectDone(next, expected(second, eggs: 2, jam: 2))
    }

    /// Changed on both sides since: nobody can know, so it says so, and not twice.
    @Test func aCountThatNobodyKnows() async throws {
        try await fillServer()
        let (_, jam) = try await fillPhone()
        let connecting = try await connectAndMatch()
        await server.fail(nil, .answerLost)
        await connecting.answer(.other)
        #expect(!phone.isConnected)
        #expect(try await counts() == ["EGGS": 6, "Jam": 3])
        try await leaveForGood(connecting)
        let there = try #require(await server.phone("other").parent(jam.parent.id).products.first?.lots.first)
        try await server.make(CommandContent(type: .use, lot: LotRef(there), count: 1))
        try await phone.putIn(2, of: jam, at: "Cellar")

        let next = try await connectAndMatch()
        let line = try #require(try next.asked.same.products.last)
        #expect(line.isUnclear)
        #expect((line.here, line.there, line.after) == (5, 2, 2))
        await next.answer(.same)
        try await expectDone(next, ["EGGS": 4, "Jam": 2])
    }

    /// The same in a pause: then it is said at the end.
    @Test func aCountThatNobodyKnowsAfterAPause() async throws {
        try await fillServer()
        let (_, jam) = try await fillPhone()
        let connecting = try await connectAndMatch()
        await server.fail(nil, .answerLost)
        await connecting.answer(.other)
        await phone.leave()
        let there = try #require(await server.phone("other").parent(jam.parent.id).products.first?.lots.first)
        try await server.make(CommandContent(type: .use, lot: LotRef(there), count: 1))
        try await phone.putIn(2, of: jam, at: "Cellar")
        let next = try await phone.connect(with: session)
        #expect(try next.shortfall == Shortfall(
            refused: [], differences: [.init(productId: jam.id, name: "Jam", here: 5, there: 2, isUnclear: true)]))
        #expect(phone.hasHousehold)
        next.finishAnyway()
        await next.settled()
        #expect(next.step == .finished(hasHistory: false, isComplete: false))
        #expect(try await counts() == ["EGGS": 6, "Jam": 2])
    }

    /// Some of the history was sent to an empty household. Then somebody else started to use it.
    @Test(arguments: [Food.same, .other]) func othersCameAfterAPartOfTheHistory(food: Food) async throws {
        let (eggs, _) = try await fillPhone()
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .slow(done: 4), .lost)
        try await connecting.matchSuggested()
        #expect(connecting.step == .sending(.changes(4, of: 6)))
        try await leaveForGood(connecting)
        let bread = UUID()
        try await server.make(.parent(ParentCreate(id: bread, name: "Bread", defaultLocationId: server.pantry)))
        try await phone.putIn(1, of: eggs, at: "Pantry")
        let next = try await connectAndMatch()
        let preview = try next.asked
        #expect(!preview.isQuestion, "All of it came from here")
        #expect(preview.same.products.map(\.origin) == [.phone, .new])
        await next.answer(food)
        try await expectDone(next, ["Eggs": 3, "Jam": 3])
    }

    /// The household is empty again, but the ids of what was there cannot be used a second time.
    @Test func othersDeletedAPartOfTheHistory() async throws {
        let (eggs, jam) = try await fillPhone()
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .slow(done: 4), .lost)
        try await connecting.matchSuggested()
        try await leaveForGood(connecting)
        for product in [eggs, jam] {
            guard let there = try? await server.phone("other").parent(product.parent.id) else { continue }
            for lot in there.products.flatMap(\.lots) {
                try await server.make(CommandContent(type: .use, lot: LotRef(lot), count: lot.count))
            }
            try await server.make(CommandContent(
                type: .deleteParent, parentId: product.parent.id, productCount: there.products.count))
        }
        #expect(try await counts().isEmpty)
        let next = try await connectAndMatch()
        let preview = try next.asked
        #expect(!preview.isQuestion)
        // They had arrived, and are used up there but not here.
        #expect(preview.same.products.map(\.isUnclear) == [true, false])
        await next.answer(.same)
        try await expectDone(next, ["Jam": 3])
    }

    /// Without anybody else, it goes on with the history.
    @Test func nobodyCameAfterAPartOfTheHistory() async throws {
        let (eggs, _) = try await fillPhone()
        let connecting = try await phone.connect(with: session)
        await server.fail(nil, .slow(done: 4), .lost)
        try await connecting.matchSuggested()
        try await leaveForGood(connecting)
        try await phone.putIn(1, of: eggs, at: "Pantry")
        let next = try await phone.connect(with: session)
        #expect(next.step == .finished(hasHistory: true))
        #expect(try await counts() == ["Eggs": 3, "Jam": 3])
        #expect(try await phone.api.history(before: nil).events.count == 3)
    }

    /// A location is deleted right before the commands arrive. They are refused, and it is matched again.
    @Test func aLocationIsDeletedMeanwhile() async throws {
        try await fillServer()
        _ = try await fillPhone()
        let connecting = try await connectAndMatch()
        await server.fail(nil, .overtaken(by: CommandContent(type: .deleteLocation, locationId: server.cellar)))
        await connecting.answer(.same)
        let (from, to) = try connecting.matching
        #expect(from.map(\.name) == ["Cellar"])
        #expect(to.map(\.id) == [server.pantry])
        #expect(try phone.api.isAlone)
        // The app ends here.
        await phone.restart()
        let next = try await connectAndMatch()
        if case .asking = next.step { await next.answer(.same) }
        try await expectDone(next, ["EGGS": 4, "Jam": 3])
    }

    private func locationsThere() async throws -> [String] {
        try await server.phone("other").stock().locations.map(\.name)
    }

    /// Only once somebody has seen what will happen, also if it does not work the first time
    @Test func aMissingLocationIsAddedAfterTheAnswer() async throws {
        try await fillServer()
        let (eggs, _) = try await fillPhone()
        _ = try await phone.api.createLocation(Location(id: UUID(), name: "Shed"))
        try await phone.putIn(1, of: eggs, at: "Shed")
        let connecting = try await phone.connect(with: session)
        try await connecting.matchAdding()
        #expect(try connecting.asked.other.products.map(\.after) == [7, 3])
        #expect(await server.requests.allSatisfy { $0.commands == 0 }, "Nothing is sent before")
        #expect(try await locationsThere() == ["Cellar", "Pantry"])

        await server.fail(nil, .answerLost)
        await connecting.answer(.other)
        #expect(connecting.problem != nil)
        #expect(try !connecting.asked.other.products.isEmpty)
        await connecting.answer(.other)
        try await expectDone(connecting, ["EGGS": 7, "Jam": 3])
        #expect(try await locationsThere() == ["Cellar", "Pantry", "Shed"])
    }

    @Test(arguments: [false, true]) func notConnectingAfterChoosingANewLocation(isAdded: Bool) async throws {
        try await fillServer()
        try await phone.putIn(3, of: phone.addProduct("Jam", at: "Cellar"), at: "Cellar")
        _ = try await phone.api.createLocation(Location(id: UUID(), name: "Shed"))
        try await phone.putIn(1, of: phone.addProduct("Bread", at: "Shed"), at: "Shed")
        let connecting = try await phone.connect(with: session)
        try await connecting.matchAdding()
        if isAdded {
            await server.fail(nil, nil, .lost)
            await connecting.answer(.same)
        }
        try await leaveForGood(connecting)
        #expect(try await counts() == ["EGGS": 4])
        #expect(try await locationsThere().contains("Shed") == isAdded)
        #expect(try await phone.count() == 4)

        let next = try await phone.connect(with: session)
        try await next.matchAdding()
        await next.answer(.same)
        try await expectDone(next, ["Bread": 1, "EGGS": 4, "Jam": 3])
        #expect(try await locationsThere() == ["Cellar", "Pantry", "Shed"])
    }

    /// The server says that it has done all, but has not. It gets another chance.
    @Test func theServerForgetsSomething() async throws {
        try await fillServer()
        _ = try await fillPhone()
        let connecting = try await connectAndMatch()
        await server.fail(nil, .forgetful)
        await connecting.answer(.other)
        try await expectDone(connecting, ["EGGS": 6, "Jam": 3])
    }

    /// And if it never does, nothing is lost.
    @Test func theServerForgetsItAlways() async throws {
        try await fillServer()
        let (_, jam) = try await fillPhone()
        let connecting = try await connectAndMatch()
        await server.fail([nil] + Array(repeating: .forgetful, count: 20))
        await connecting.answer(.same)
        let shortfall = try connecting.shortfall
        #expect(shortfall.differences == [.init(productId: jam.id, name: "Jam", here: 3, there: 0, isUnclear: false)])
        #expect(phone.hasHousehold)
        #expect(try phone.api.isAlone)
        await server.fail()
        connecting.finishAnyway()
        await connecting.settled()
        #expect(connecting.step == .finished(hasHistory: false, isComplete: false))
        #expect(try await counts() == ["EGGS": 4], "As it was shown")
    }

    /// Somebody else deletes a product before its stock arrives, when there is no time for another try.
    @Test func whatIsRefusedAtTheEndIsShown() async throws {
        try await fillServer()
        let (_, jam) = try await fillPhone()
        let connecting = try await connectAndMatch()
        let delete = CommandContent(type: .deleteProduct, productId: jam.id)
        await server.fail(nil, .forgetful, .forgetful, .overtaken(by: delete))
        await connecting.answer(.same)
        let shortfall = try connecting.shortfall
        #expect(shortfall.refused.map(\.command.content.type) == [.add])
        #expect(shortfall.differences.map(\.name) == ["Jam"])
        // Trying it again makes it good.
        await connecting.again()
        try await expectDone(connecting, ["EGGS": 4, "Jam": 3])
    }

    /// The answer was for one household, and then somebody signs in to another one.
    @Test func anotherHouseholdIsAskedAgain() async throws {
        try await fillServer()
        _ = try await fillPhone()
        let first = try await connectAndMatch()
        await server.fail(nil, .slow(done: 1), .lost)
        await first.answer(.other)
        #expect(!phone.isConnected)
        await phone.restart()

        let next = MergingTests(SyncServer(), self)
        try await next.fillServer()
        await transport.use(next.server)
        phone.model.connect()
        let connecting = try #require(phone.model.connecting)
        try await connecting.signedIn(to: SyncServer.url, with: next.session)
        await connecting.settled()
        try await connecting.matchSuggested()
        #expect(try connecting.asked.isQuestion)
        await connecting.answer(.same)
        #expect(connecting.step == .finished(hasHistory: false))
        #expect(try await next.counts() == ["EGGS": 4, "Jam": 3])
    }

    /// Between the last answer and the note that everything is there
    @Test func theAppEndsBeforeTheEnd() async throws {
        try await fillServer()
        _ = try await fillPhone()
        let connecting = try await connectAndMatch()
        await connecting.close()
        // The same as in `Connecting.send`
        let local = LocalStore.beside(server: SyncServer.url, user: server.userId.uuidString, in: phone.stores)
        let other = server.phone(at: local.household, version: Bundle.main.version), old = try phone.api
        let stock = try await old.stock()
        let places = Dictionary(uniqueKeysWithValues: stock.locations.map {
            ($0.id, $0.name == "Pantry" ? server.pantry : server.cellar)
        })
        try await old.startMerging(.other, places: places)
        let commands = try #require(try await old.prepare(for: other.latest(), places: places))
        #expect(try await other.take(commands))
        try await other.sync()
        let ending = try await old.finishConnection(with: other.current(), touched: [], refused: [], isLast: false)
        #expect(ending == .finished)
        try await other.close()
        await phone.restart()
        #expect(phone.isConnected)
        #expect(try await phone.count() == 9)
    }

    @Test func forgettingAllThatWasRefused() async throws {
        try await fillServer()
        let api = server.phone()
        _ = try await api.stock()
        await server.setUnreachable(true)
        for _ in 0..<3 {
            _ = try await api.send(.add(
                id: UUID(), productId: theirEggs, locationId: server.cellar, expiresOn: nil, count: 1))
        }
        await server.setUnreachable(false)
        try await server.make(CommandContent(type: .deleteLocation, locationId: server.cellar))
        try await api.sync()
        let refused = try await api.syncState().refused
        #expect(refused.count == 3)
        try await api.forget(Array(refused.prefix(2)))
        #expect(try await api.syncState().refused == [refused[2]])
    }
}

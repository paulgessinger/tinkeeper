import Foundation
import Testing
@testable import Tinkeeper

/// With the development login
private nonisolated let realServer = ProcessInfo.processInfo.environment["TINKEEPER_TEST_SERVER"].flatMap(URL.init)

/// Two phones and a real server, which `just test-sync` starts for this. Each test has a household of its own.
@Suite(.enabled(if: realServer != nil)) struct RealServerTests {
    /// Can fail on the way there or back.
    private actor Line: HTTPTransport {
        var isUnreachable = false
        var losesNextAnswer = false
        /// Then there is no connection any more.
        var left: Int?
        func setUnreachable(_ isUnreachable: Bool) { self.isUnreachable = isUnreachable }
        func loseNextAnswer() { losesNextAnswer = true }
        func allow(_ requests: Int?) { left = requests }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            guard !isUnreachable, left != 0 else { throw URLError(.notConnectedToInternet) }
            left = left.map { $0 - 1 }
            let answer = try await ServerAPI.session.data(for: request)
            if losesNextAnswer {
                losesNextAnswer = false
                throw URLError(.networkConnectionLost)
            }
            return answer
        }
    }

    /// The answer of the login is an address of the app, which nothing can open here.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        // The compiler crashes with the async one.
        func urlSession(
            _: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
            newRequest _: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) { completionHandler(nil) }
    }

    private struct Phone {
        let session: Session
        let line = Line()
        let file = SyncServer.newFile
        /// Another start of the app each time
        func open(version: String = "1") throws -> LocalAPI {
            let api = ServerAPI(server: try #require(realServer), token: session.token, transport: line)
            return LocalAPI(file, server: api, appVersion: version)
        }
    }

    private let household = "Test \(UUID())"

    private func signIn(as name: String = "Demo") async throws -> Phone {
        let server = try #require(realServer)
        let attempt = LoginAttempt(server: server)
        var request = URLRequest(url: attempt.url)
        request.httpMethod = "POST"
        request.setValue(server.absoluteString, forHTTPHeaderField: "Origin")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        form.queryItems = [.init(name: "name", value: name), .init(name: "household", value: household)]
        request.httpBody = form.percentEncodedQuery.map { Data($0.utf8) }
        let (_, response) = try await URLSession.shared.data(for: request, delegate: NoRedirects())
        let location = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location")
        let callback = try #require(location.flatMap(URL.init))
        return Phone(session: try await ServerAPI(server: server, token: nil).exchange(attempt.exchange(for: callback)))
    }

    private func addProduct(_ name: String, code: String? = nil, to api: LocalAPI) async throws -> Product {
        let location = try #require(await api.stock().locations.first)
        let parent = try await api.createParent(ParentCreate(id: UUID(), name: name, defaultLocationId: location.id))
        return try await api.createProduct(
            ProductCreate(id: UUID(), parentId: parent.id, barcode: code.map { Barcode(code: $0) }))
    }

    @discardableResult
    private func putIn(_ count: Int, of product: Product, on api: LocalAPI) async throws -> EventResult {
        let location = try #require(await api.stock().locations.first)
        return try await api.send(.add(
            id: UUID(), productId: product.id, locationId: location.id, expiresOn: nil, count: count))
    }

    private func count(on api: LocalAPI) async throws -> Int {
        try await api.stock().parents.reduce(0) { $0 + $1.count }
    }

    /// Everything that the pages show.
    private func expectSame(_ one: LocalAPI, _ two: LocalAPI) async throws {
        #expect(try await one.stock() == two.stock())
        #expect(try await one.products() == two.products())
        #expect(try await one.inbox() == two.inbox())
        #expect(try await one.history(before: nil) == two.history(before: nil))
    }

    @Test func signsInAndSyncsBothWays() async throws {
        let phone = try await signIn(), other = try await signIn(as: "Other")
        let one = try phone.open(), two = try other.open()
        #expect(try await one.me().name == "Demo")
        #expect(try await one.me().id == phone.session.user.id)
        #expect(try await !one.stock().locations.isEmpty)

        let eggs = try await addProduct("Eggs", code: "4000000002741", to: one)
        let added = try await putIn(3, of: eggs, on: one)
        try await one.sync()
        #expect(try await count(on: two) == 3, "The first time it gets everything")
        let lot = try #require(await two.parent(eggs.parent.id).products.first?.lots.first)
        #expect(lot.id == added.lots.first?.id, "Phone and server make the same lot")
        _ = try await two.send(.use(id: UUID(), lotId: lot.id, count: 1))
        _ = try await two.addToInbox(InboxCreate(id: UUID(), code: "5449000000996", scans: 2))
        try await two.sync()
        try await one.sync()
        #expect(try await count(on: one) == 2)
        #expect(try await one.history(before: nil).events.map(\.userName) == ["Other", "Demo"])
        try await expectSame(one, two)
    }

    @Test func bothChangeSomethingWithoutAConnection() async throws {
        let phone = try await signIn(), other = try await signIn()
        let one = try phone.open(), two = try other.open()
        let eggs = try await addProduct("Eggs", to: one)
        let lot = try #require(try await putIn(5, of: eggs, on: one).lots.first)
        try await one.sync()
        try await two.sync()

        await phone.line.setUnreachable(true)
        await other.line.setUnreachable(true)
        let cellar = try #require(await one.stock().locations.last)
        _ = try await one.send(.move(id: UUID(), lotId: lot.id, locationId: cellar.id, count: 5))
        _ = try await two.send(.use(id: UUID(), lotId: lot.id, count: 2))
        // Both make the same product.
        let bread = try await addProduct("Bread", code: "4000000002741", to: one)
        let same = try await addProduct("Bread", code: "4000000002741", to: two)
        try await putIn(1, of: bread, on: one)
        try await putIn(1, of: same, on: two)
        await #expect(throws: APIError.self) { try await two.sync() }
        #expect(try await two.syncState().unsent == 4)

        await phone.line.setUnreachable(false)
        await other.line.setUnreachable(false)
        try await one.sync()
        try await two.sync()
        try await one.sync()
        #expect(try await two.syncState() == SyncState(syncedAt: two.syncState().syncedAt))
        #expect(try await one.stock().parents.map(\.name) == ["Bread", "Eggs"])
        #expect(try await one.stock().parents.map(\.count) == [2, 3])
        #expect(try await one.stock().parents.last?.locationIds == [cellar.id])
        try await expectSame(one, two)
    }

    @Test func aLostAnswerAndARestart() async throws {
        let phone = try await signIn()
        let api = try phone.open()
        let eggs = try await addProduct("Eggs", to: api)
        try await putIn(2, of: eggs, on: api)
        await phone.line.loseNextAnswer()
        await #expect(throws: APIError.self) { try await api.sync() }
        #expect(try await api.syncState().unsent == 3)

        // The app was ended, and more is changed before it has a connection.
        let next = try phone.open()
        try await putIn(1, of: eggs, on: next)
        #expect(try await count(on: next) == 3)
        try await next.sync()
        #expect(try await (count(on: next), next.syncState().unsent) == (3, 0))
        let other = try await signIn().open()
        #expect(try await count(on: other) == 3)
        try await expectSame(next, other)

        // An update of the app gets the same once more.
        let updated = try phone.open(version: "2")
        try await updated.sync()
        try await expectSame(updated, other)
    }

    @Test func manyChangesAndRows() async throws {
        let phone = try await signIn()
        let api = try phone.open()
        let eggs = try await addProduct("Eggs", to: api)
        for _ in 0..<1100 { try await putIn(1, of: eggs, on: api) }
        try await api.sync()
        #expect(try await (count(on: api), api.syncState().unsent) == (1100, 0))
        let other = try await signIn().open()
        #expect(try await count(on: other) == 1100)
        try await expectSame(api, other)
    }

    @Test func theLastItemIsTakenTwice() async throws {
        let one = try await signIn().open(), two = try await signIn().open()
        let eggs = try await addProduct("Eggs", to: one)
        let lot = try #require(try await putIn(1, of: eggs, on: one).lots.first)
        let cellar = try #require(await one.stock().locations.last)
        _ = try await one.send(.add(
            id: UUID(), productId: eggs.id, locationId: cellar.id, expiresOn: nil, count: 1))
        try await one.sync()
        try await two.sync()
        _ = try await one.send(.use(id: UUID(), lotId: lot.id, count: 1))
        _ = try await two.send(.use(id: UUID(), lotId: lot.id, count: 1))
        try await one.sync()
        try await two.sync()
        let change = try #require(try await two.syncState().refused.first)
        #expect(change.refusal.code == "not_enough_stock")
        #expect(try await count(on: two) == 1)
        let left = try #require(await two.parent(eggs.parent.id).products.first?.lots.first)
        _ = try await two.perform(change, with: left)
        try await two.sync()
        try await one.sync()
        #expect(try await count(on: one) == 0)
        try await expectSame(one, two)
    }

    @Test func aBarcodeThatSomebodyElseHasJustAdded() async throws {
        let one = try await signIn().open(), two = try await signIn().open()
        _ = try await two.stock()
        let eggs = try await addProduct("Eggs", code: "4000000002741", to: one)
        try await one.sync()
        let lookup = try await two.lookUp("4000000002741")
        #expect((lookup.status, lookup.product?.id) == (.known, eggs.id))
    }

    @Test func anEndedSession() async throws {
        let phone = try await signIn()
        let api = try phone.open()
        _ = try await addProduct("Eggs", to: api)
        try await ServerAPI(server: try #require(realServer), token: phone.session.token).signOut()
        await #expect(throws: APIError.signedOut) { try await api.sync() }
        #expect(try await api.syncState().unsent == 2, "For signing in again")
    }

    @Test func receiptsAreOnTheServer() async throws {
        let api = try await signIn().open()
        let eggs = try await addProduct("Eggs", to: api)
        #expect(await api.canReadReceipts())
        let receipt = ReceiptParser.parse(ReceiptParserTests.rewe.components(separatedBy: "\n"))
        let read = try await api.readReceipt(ReceiptCreate(receipt))
        let line = try #require(read.items.first), location = try #require(await api.stock().locations.first)
        let mark = ReceiptMark(lineId: line.id, amount: line.amount, currency: read.currency.rawValue)
        let add = EventRequest.add(
            id: UUID(), productId: eggs.id, locationId: location.id, expiresOn: nil, count: 2, receipt: mark)
        let added = try await api.send(add)
        #expect(added.parent.count == 2)
        #expect(try await count(on: api) == 2, "It is on the phone at once")
        #expect(try await api.receipt(read.id).items.first?.state == .putIn)
        _ = try await api.send(.undo(id: UUID(), eventId: add.id))
        #expect(try await api.receipt(read.id).items.first?.state == nil)
    }

    // MARK: Connecting a household

    /// Without moves
    private static let events = 60 * 3 + 12 + 3

    /// Everything that can be in a household: several products and lots, moves, what was undone, merged and deleted, and
    /// something that waits to be sorted out.
    private func fill(_ phone: PhoneWithoutServer) async throws {
        let api = try phone.api, stock = try await api.stock()
        func location(_ name: String) throws -> UUID { try #require(stock.locations.first { $0.name == name }).id }
        let shelf = try location("Shelf"), cellar = try location("Basement"), pantry = try location("PANTRY")
        let eggs = try await phone.addProduct("Eggs", code: "4000000002741", at: "PANTRY")
        let tomatoes = try await phone.addProduct("Tomatoes", at: "Shelf")
        let passata = try await phone.addProduct("Passata", at: "Shelf")
        let jam = try await phone.addProduct("Jam", at: "Basement")
        for round in 0..<60 {
            try await phone.putIn(3, of: eggs, at: "PANTRY")
            let there = try await phone.putIn(4, of: tomatoes, at: "Shelf")
            let lot = try #require(there.lots.first { $0.locationId == shelf })
            // Both become the same one on the server.
            _ = try await api.send(.move(id: UUID(), lotId: lot.id, locationId: cellar, count: round % 4 + 1))
            let used = try #require(try await api.parent(eggs.parent.id).products.first?.lots.first)
            let use = EventRequest.use(id: UUID(), lotId: used.id, count: 2)
            _ = try await api.send(use)
            if round % 5 == 0 { _ = try await api.send(.undo(id: UUID(), eventId: use.id)) }
        }
        try await phone.putIn(2, of: passata, at: "Shelf")
        _ = try await api.mergeParent(passata.parent.id, ParentMerge(intoId: tomatoes.parent.id))
        let gone = try #require(try await phone.putIn(1, of: jam, at: "Basement").lots.first)
        _ = try await api.send(.discard(id: UUID(), lotId: gone.id, count: 1))
        try await api.deleteParent(jam.parent.id, productCount: 1)
        _ = try await api.updateParent(eggs.parent.id, ParentUpdate(
            name: "Large eggs", defaultLocationId: cellar, minimum: Minimum(value: 6, unit: .items), asksForExpiry: true,
            asksForWeight: false))
        _ = try await api.addToInbox(InboxCreate(id: UUID(), code: "5449000000996", scans: 2, locationId: pantry))
    }

    /// As people see it, whatever the locations are.
    private struct Seen: Equatable {
        let counts: [String: Int]
        let inbox: [String: Int]
        let events: [UUID]
        let names: [String]
    }

    private func seen(_ api: LocalAPI) async throws -> Seen {
        var events: [StockEvent] = [], next: UUID?
        repeat {
            let page = try await api.history(before: next)
            events += page.events
            next = page.nextBefore
        } while next != nil
        // A move within the same location says nothing any more.
        events.removeAll { $0.type == .move }
        let parents = try await api.stock().parents, inbox = try await api.inbox()
        return Seen(
            counts: Dictionary(uniqueKeysWithValues: parents.map { ($0.name, $0.count) }),
            inbox: Dictionary(uniqueKeysWithValues: inbox.map { ($0.code, $0.scans) }),
            events: events.map(\.id), names: events.map(\.productName))
    }

    private func newPhone(_ line: Line) -> PhoneWithoutServer {
        PhoneWithoutServer(line, locations: ["PANTRY", "Shelf", "Basement", "Garage"])
    }

    @Test func connectsAHouseholdWithALongHistory() async throws {
        let server = try #require(realServer)
        let login = try await signIn(), phone = newPhone(login.line)
        try await fill(phone)
        let before = try await seen(phone.api)
        #expect(before.events.count == Self.events)
        #expect(before.counts == ["Large eggs": 60 + 24, "Tomatoes": 242])

        let connecting = try await phone.connect(to: server, with: login.session)
        guard case let .matching(from, _) = connecting.step else {
            throw Connecting.Unexpected(step: connecting.step, problem: connecting.problem)
        }
        #expect(from.map(\.name) == ["Basement", "PANTRY", "Shelf"])
        #expect(from.map { $0.same == nil } == [true, false, true])
        try await connecting.matchSuggested(orTo: "Cellar")
        #expect(connecting.step == .finished(hasHistory: true))

        let after = try await seen(phone.api)
        #expect(after == before)
        #expect(try await phone.api.syncState().refused.isEmpty)
        let tomatoes = try #require(await phone.api.stock().parents.first { $0.name == "Tomatoes" })
        #expect(tomatoes.locationIds.count == 1, "Shelf and basement are one place now")
        // Another phone has the same.
        let other = try await signIn().open()
        try await expectSame(phone.api, other)
        #expect(try await seen(other) == before)
        #expect(try await other.history(before: nil).events.first?.userName == "Demo")
    }

    /// Each time it gets a bit further, and people go on using it.
    @Test func connectingIsInterruptedAgainAndAgain() async throws {
        let server = try #require(realServer)
        let login = try await signIn(), phone = newPhone(login.line)
        try await fill(phone)
        let connecting = try await phone.connect(to: server, with: login.session)
        await login.line.allow(1)
        try await connecting.matchSuggested(orTo: "Cellar")
        #expect(connecting.problem != nil)
        let eggs = try #require(await phone.api.products().parents.first { $0.parent.name == "Large eggs" }?.products.first)
        for round in 0..<40 where !phone.isConnected {
            await phone.restart()
            #expect(!phone.isConnected)
            try await phone.putIn(1, of: eggs, at: "PANTRY")
            await login.line.allow(round % 5 + 1)
            if round % 3 == 0 { await login.line.loseNextAnswer() }
            let next = try await phone.connect(to: server, with: login.session)
            // Until something has arrived, everything can be decided again.
            if case .matching = next.step { try await next.matchSuggested(orTo: "Cellar") }
        }
        await login.line.allow(nil)
        #expect(phone.isConnected)
        let other = try await signIn().open()
        try await phone.api.sync()
        try await expectSame(phone.api, other)
        let events = try await seen(other).events
        #expect(Set(events).count == events.count)
        let extra = events.count - Self.events
        #expect(extra > 1)
        #expect(try await seen(other).counts == ["Large eggs": 84 + extra, "Tomatoes": 242])
    }

    @Test func aHouseholdThatIsInUseIsLeftAlone() async throws {
        let server = try #require(realServer)
        let login = try await signIn(), other = try login.open()
        try await putIn(1, of: addProduct("Bread", to: other), on: other)
        try await other.sync()
        let phone = newPhone(login.line)
        try await fill(phone)
        #expect(try await phone.connect(to: server, with: login.session).step == .occupied)
        try await other.sync()
        #expect(try await count(on: other) == 1)
    }

    @Test func cancellingSignsOut() async throws {
        let server = try #require(realServer)
        let login = try await signIn(), phone = newPhone(login.line)
        try await fill(phone)
        let connecting = try await phone.connect(to: server, with: login.session)
        try await connecting.cancel()
        #expect(try await phone.count() == 326)
        // In the background
        for _ in 0..<200 {
            do { _ = try await login.open().sync() } catch APIError.signedOut { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("The session is still there")
    }
}

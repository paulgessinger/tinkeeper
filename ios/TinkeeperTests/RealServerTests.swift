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
        /// Something that happens before the request to sync after this many others.
        private var interruption: (after: Int, body: @Sendable () async throws -> Void)?
        func interrupt(after: Int, _ body: @escaping @Sendable () async throws -> Void) { interruption = (after, body) }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            guard !isUnreachable, left != 0 else { throw URLError(.notConnectedToInternet) }
            left = left.map { $0 - 1 }
            if let now = interruption, request.url?.path().hasSuffix("/sync") == true {
                interruption = now.after == 0 ? nil : (now.after - 1, now.body)
                if now.after == 0 { try await now.body() }
            }
            let answer = try await ServerAPI.session.data(for: request)
            if losesNextAnswer {
                losesNextAnswer = false
                throw URLError(.networkConnectionLost)
            }
            return answer
        }
    }

    /// Each request comes from another home, as the server only lets one try to sign in so often. It believes this
    /// because it could come from a proxy on the same computer.
    private nonisolated struct Elsewhere: HTTPTransport {
        static func moved(_ request: URLRequest) -> URLRequest {
            var request = request
            let address = "10.\(Int.random(in: 0...255)).\(Int.random(in: 0...255)).\(Int.random(in: 1...254))"
            request.setValue(address, forHTTPHeaderField: "X-Forwarded-For")
            return request
        }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            try await ServerAPI.session.data(for: Self.moved(request))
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

    /// Sends a form of the web interface.
    private nonisolated static func post(
        _ url: URL, _ form: [String: String] = [:], cookie: String? = nil
    ) async throws -> HTTPURLResponse {
        let server = try #require(realServer)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue(server.absoluteString, forHTTPHeaderField: "Origin")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        var body = URLComponents()
        body.queryItems = form.map { .init(name: $0.key, value: $0.value) }
        request.httpBody = body.percentEncodedQuery.map { Data($0.utf8) }
        let (_, response) = try await URLSession.shared.data(for: Elsewhere.moved(request), delegate: NoRedirects())
        return try #require(response as? HTTPURLResponse)
    }

    /// As somebody does on the web
    private nonisolated static func deleteLocation(_ id: UUID, in household: String) async throws {
        let server = try #require(realServer)
        let form = ["name": "Somebody", "household": household]
        let login = try await post(server.appending(path: "login"), form)
        let cookie = try #require(login.value(forHTTPHeaderField: "Set-Cookie")?.split(separator: ";").first)
        let path = "settings/locations/\(id.uuidString.lowercased())/delete"
        let answer = try await post(server.appending(path: path), cookie: String(cookie))
        #expect(answer.value(forHTTPHeaderField: "Location")?.contains("location-deleted") == true)
    }

    private func signIn(as name: String = "Demo") async throws -> Phone {
        let server = try #require(realServer)
        let attempt = LoginAttempt(server: server)
        let response = try await Self.post(attempt.url, ["name": name, "household": household])
        let location = response.value(forHTTPHeaderField: "Location")
        let callback = try #require(location.flatMap(URL.init))
        let api = ServerAPI(server: server, token: nil, transport: Elsewhere())
        return Phone(session: try await api.exchange(attempt.exchange(for: callback)))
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

    @Test func bothTakeEggsOutOfTheSameBox() async throws {
        let one = try await signIn().open(), two = try await signIn().open()
        var eggs = try await addProduct("Eggs", to: one)
        eggs = try await one.updateProduct(
            eggs.id, ProductUpdate(edits: ProductInfo(size: Size(value: 6, unit: .pieces))))
        let lot = try #require(try await putIn(1, of: eggs, on: one).lots.first)
        try await one.sync()
        try await two.sync()
        _ = try await one.send(.use(id: UUID(), lotId: lot.id, count: 1, amount: Part(value: 2, unit: .pieces)))
        let late = try await two.send(
            .discard(id: UUID(), lotId: lot.id, count: 1, amount: Part(value: 1, unit: .pieces)))
        try await one.sync()
        try await two.sync()
        try await one.sync()
        #expect(try await two.syncState().refused.isEmpty)
        #expect(try await one.stock().parents.first?.total == Size(value: 3, unit: .pieces))
        try await expectSame(one, two)

        _ = try await two.send(.undo(id: UUID(), eventId: late.event.id))
        try await two.sync()
        try await one.sync()
        #expect(try await one.parent(eggs.parent.id).products[0].lots.map(\.left?.value) == [4])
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

    /// Both change them without a connection. Nobody needs to be an administrator.
    @Test func bothChangeTheLocations() async throws {
        let phone = try await signIn(), other = try await signIn(as: "Other")
        let one = try phone.open(), two = try other.open()
        let eggs = try await addProduct("Eggs", to: one)
        try await one.sync()
        try await two.sync()
        let names = try await one.stock().locations
        #expect(names.map(\.name) == ["Cellar", "Freezer", "Fridge", "Pantry"])
        let freezer = names[1], fridge = names[2], pantry = names[3]

        // The same new one, and both put something there.
        for (api, name) in [(one, "Attic"), (two, "attic")] {
            let attic = try await api.createLocation(Location(id: UUID(), name: name))
            _ = try await api.send(.add(
                id: UUID(), productId: eggs.id, locationId: attic.id, expiresOn: nil, count: 1))
        }
        // One puts something into what the other deletes, and the other way around.
        _ = try await one.send(.add(id: UUID(), productId: eggs.id, locationId: freezer.id, expiresOn: nil, count: 1))
        try await two.deleteLocation(freezer.id)
        try await one.deleteLocation(fridge.id)
        _ = try await two.send(.add(id: UUID(), productId: eggs.id, locationId: fridge.id, expiresOn: nil, count: 1))
        // One gives a name that the other has given to another one.
        try await one.renameLocation(Location(id: pantry.id, name: "Larder"))
        try await two.renameLocation(Location(id: names[0].id, name: "larder"))

        await phone.line.loseNextAnswer()
        await #expect(throws: APIError.self) { try await one.sync() }
        try await one.sync()
        try await two.sync()
        try await one.sync()
        try await expectSame(one, two)
        #expect(try await one.stock().locations.map(\.name) == ["Attic", "Cellar", "Freezer", "Larder"])
        #expect(try await count(on: one) == 3)
        #expect(try await one.syncState().refused.isEmpty)
        let refused = try await two.syncState().refused
        #expect(refused.map { String(localized: $0.title) } == ["Put in 1 Eggs", "Rename “Cellar” to “larder”"])
        #expect(refused.map(\.reason) == ["The location does not exist any more.", "This name exists already."])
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
            asksForWeight: false, asksForAmount: false))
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

    /// Somebody else adds one of them at the same moment.
    @Test func connectsAndAddsLocations() async throws {
        let server = try #require(realServer)
        let login = try await signIn(), phone = newPhone(login.line), other = try await signIn(as: "Other").open()
        try await fill(phone)
        let before = try await seen(phone.api)
        let connecting = try await phone.connect(to: server, with: login.session)
        await login.line.interrupt(after: 1) {
            _ = try await other.createLocation(Location(id: UUID(), name: "SHELF"))
            try await other.sync()
        }
        try await connecting.matchAdding()
        #expect(connecting.step == .finished(hasHistory: true), "\(connecting.problem ?? "")")
        #expect(try await seen(phone.api) == before)
        #expect(try await phone.api.syncState().refused.isEmpty)
        try await other.sync()
        try await expectSame(phone.api, other)
        #expect(try await other.stock().locations.map(\.name)
            == ["Basement", "Cellar", "Freezer", "Fridge", "Pantry", "SHELF"])
        let tomatoes = try #require(await other.stock().parents.first { $0.name == "Tomatoes" })
        #expect(tomatoes.locationIds.count == 2, "They are not put together any more")
    }

    /// Each time it gets a bit further, and people go on using it.
    @Test(arguments: [false, true]) func connectingIsInterruptedAgainAndAgain(addsLocations: Bool) async throws {
        let server = try #require(realServer)
        let login = try await signIn(), phone = newPhone(login.line)
        try await fill(phone)
        let connecting = try await phone.connect(to: server, with: login.session)
        func match(_ connecting: Connecting) async throws {
            if addsLocations {
                try await connecting.matchAdding()
            } else {
                try await connecting.matchSuggested(orTo: "Cellar")
            }
        }
        await login.line.allow(1)
        try await match(connecting)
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
            if case .matching = next.step { try await match(next) }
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
        #expect(try await other.stock().locations.map(\.name)
            == (addsLocations ? ["Basement"] : []) + ["Cellar", "Freezer", "Fridge", "Pantry"]
            + (addsLocations ? ["Shelf"] : []))
    }

    /// A long history, and at its end something in the garage, which becomes the freezer
    private func fillWithGarage(_ phone: PhoneWithoutServer) async throws -> Product {
        try await fill(phone)
        let skis = try await phone.addProduct("Ski wax", code: "4000000000013", at: "Garage")
        try await phone.putIn(5, of: skis, at: "Garage")
        return skis
    }

    /// The freezer for the garage, and the cellar for everything else that is not there
    private func match(_ connecting: Connecting, garage: String) async throws -> UUID {
        let (from, to) = try connecting.matching
        let freezer = try #require(to.first { $0.name == garage }).id
        let cellar = try #require(to.first { $0.name == "Cellar" }).id
        connecting.match(Dictionary(uniqueKeysWithValues: from.map { place in
            (place.id, place.name == "Garage" ? freezer : place.same ?? cellar)
        }))
        await connecting.settled()
        return freezer
    }

    @Test func aMatchedLocationIsDeletedInAPause() async throws {
        let server = try #require(realServer)
        let login = try await signIn(), phone = newPhone(login.line)
        let wax = try await fillWithGarage(phone)
        let connecting = try await phone.connect(to: server, with: login.session)
        // One to look, and two with most of the history
        let isInterrupted = Interrupted()
        await login.line.interrupt(after: 3) {
            await isInterrupted.set()
            throw URLError(.networkConnectionLost)
        }
        let freezer = try await match(connecting, garage: "Freezer")
        #expect(await isInterrupted.value)
        #expect(connecting.problem != nil)
        await phone.leave()
        try await Self.deleteLocation(freezer, in: household)
        try await phone.putIn(1, of: wax, at: "Garage")
        let before = try await seen(phone.api)
        await phone.restart()

        let next = try await phone.connect(to: server, with: login.session)
        #expect(try next.matching.0.map(\.name) == ["Garage"])
        #expect(try !next.matching.1.contains { $0.id == freezer })
        _ = try await match(next, garage: "Fridge")
        #expect(next.step == .finished(hasHistory: true))
        #expect(try await seen(phone.api) == before)
        #expect(try await phone.api.syncState().refused.isEmpty)
        try await expectSame(phone.api, signIn().open())
    }

    private actor Interrupted {
        var value = false
        func set() { value = true }
    }

    /// An administrator is faster than the last part.
    @Test func theServerRefusesSome() async throws {
        let server = try #require(realServer)
        let login = try await signIn(), phone = newPhone(login.line)
        _ = try await fillWithGarage(phone)
        let before = try await seen(phone.api)
        let connecting = try await phone.connect(to: server, with: login.session)
        let freezer = try #require(try connecting.matching.1.first { $0.name == "Freezer" }).id
        await login.line.interrupt(after: 2) { [household] in
            try await Self.deleteLocation(freezer, in: household)
        }
        _ = try await match(connecting, garage: "Freezer")
        let shortfall = try connecting.shortfall
        #expect(shortfall.refused.map(\.command.content.type) == [.createParent, .createProduct, .add])
        #expect(shortfall.differences.map(\.name) == ["Ski wax"])
        #expect(shortfall.differences.map { [$0.here, $0.there] } == [[5, 0]])

        await phone.restart()
        #expect(!phone.isConnected)
        #expect(try await seen(phone.api) == before)
        let next = try await phone.connect(to: server, with: login.session)
        #expect(next.step == .incomplete(shortfall))
        #expect(phone.hasHousehold)
        next.finishAnyway()
        await next.settled()
        #expect(next.step == .finished(hasHistory: true, isComplete: false))
        #expect(try await phone.count() == 326)
        // It goes to the inbox, and can be put in from there.
        let added = try #require(try await phone.api.syncState().refused.last)
        try await phone.api.sortOut(added)
        #expect(try await phone.api.inbox().contains { $0.code == "4000000000013" && $0.scans == 5 })
    }

    // MARK: Connecting to a household that has something in it

    /// Bread, ten eggs with the barcode of the phone, and tomatoes with another name
    private func fillServer(_ api: LocalAPI) async throws -> (eggs: Product, tomatoes: Product) {
        try await putIn(1, of: addProduct("Bread", to: api), on: api)
        let eggs = try await addProduct("Organic eggs", code: "4000000002741", to: api)
        try await putIn(10, of: eggs, on: api)
        let tomatoes = try await addProduct("TOMATOES", to: api)
        try await putIn(1, of: tomatoes, on: api)
        try await api.sync()
        return (eggs, tomatoes)
    }

    private func expected(_ food: Food, more: Int = 0) -> [String: Int] {
        // The passata of the phone was merged into its tomatoes, and is new.
        food == .same
            ? ["Bread": 1, "Organic eggs": 10, "TOMATOES": 3]
            : ["Bread": 1, "Organic eggs": 94 + more, "TOMATOES": 243]
    }

    @Test(arguments: [Food.same, .other]) func mergesIntoAHouseholdInUse(food: Food) async throws {
        let server = try #require(realServer)
        let login = try await signIn(), other = try await signIn(as: "Other").open()
        _ = try await fillServer(other)
        let phone = newPhone(login.line)
        try await fill(phone)
        let connecting = try await phone.connect(to: server, with: login.session)
        #expect(try connecting.matching.0.map(\.name) == ["Basement", "PANTRY", "Shelf"])
        try await connecting.matchSuggested(orTo: "Cellar")
        let outcome = try connecting.asked[food]
        #expect(outcome.inbox == 1)
        #expect(outcome.products.map(\.origin) == [.known, .new, .known], "Eggs, passata, tomatoes")
        await connecting.answer(food)
        #expect(connecting.step == .finished(hasHistory: false))
        #expect(try await seen(phone.api).counts == expected(food))
        #expect(try await count(on: phone.api) == outcome.totalAfter)
        #expect(try await phone.api.syncState().refused.isEmpty)
        try await other.sync()
        try await expectSame(phone.api, other)
        #expect(try await other.inbox().map(\.code) == ["5449000000996"])
    }

    /// Stopped for good now and then, with another answer each time. Others go on with their bread.
    @Test func mergingIsInterruptedAgainAndAgain() async throws {
        let server = try #require(realServer)
        let login = try await signIn(), other = try await signIn(as: "Other").open()
        _ = try await fillServer(other)
        let bread = try #require(await other.products().parents.first { $0.parent.name == "Bread" }?.products.first)
        let phone = newPhone(login.line)
        try await fill(phone)
        let eggs = try #require(await phone.api.products().parents.first { $0.parent.name == "Large eggs" }?.products.first)
        var more = 0, breads = 1, answer = Food.same, session = login.session
        for round in 0..<60 where !phone.isConnected {
            try await phone.putIn(1, of: eggs, at: "PANTRY")
            more += 1
            await login.line.allow(round % 7 + 1)
            if round % 3 == 0 { await login.line.loseNextAnswer() }
            let connecting = try await phone.connect(to: server, with: session)
            if case .matching = connecting.step { try await connecting.matchSuggested(orTo: "Cellar") }
            if case .asking = connecting.step {
                answer = round % 2 == 0 ? .same : .other
                await connecting.answer(answer)
            }
            await login.line.allow(nil)
            guard !phone.isConnected else { break }
            try await putIn(1, of: bread, on: other)
            try await other.sync()
            breads += 1
            if round % 4 == 3 {
                try await connecting.cancel()
                phone.model.connecting = nil
                session = try await signIn().session
            }
            await phone.restart()
        }
        #expect(phone.isConnected)
        var counts = expected(answer, more: more)
        counts["Bread"] = breads
        #expect(try await seen(phone.api).counts == counts)
        try await other.sync()
        try await phone.api.sync()
        try await expectSame(phone.api, other)
        #expect(try await phone.api.syncState().refused.isEmpty)
    }

    /// An administrator deletes a location right before the commands arrive, which are refused. The app never says so.
    @Test func whatWasRefusedIsMadeGood() async throws {
        let server = try #require(realServer)
        let login = try await signIn(), other = try await signIn(as: "Other").open()
        _ = try await fillServer(other)
        let phone = newPhone(login.line)
        _ = try await fillWithGarage(phone)
        let connecting = try await phone.connect(to: server, with: login.session)
        let freezer = try await match(connecting, garage: "Freezer")
        await login.line.interrupt(after: 1) { [household] in
            try await Self.deleteLocation(freezer, in: household)
        }
        await connecting.answer(.other)
        _ = try await match(connecting, garage: "Fridge")
        #expect(connecting.step == .finished(hasHistory: false))
        var counts = expected(.other)
        counts["Ski wax"] = 5
        #expect(try await seen(phone.api).counts == counts)
        #expect(try await phone.api.syncState().refused.isEmpty)
    }

    /// A part of a long history was sent, and then somebody else came.
    @Test(arguments: [Food.same, .other]) func othersCameAfterAPartOfTheHistory(food: Food) async throws {
        let server = try #require(realServer)
        let login = try await signIn(), phone = newPhone(login.line)
        try await fill(phone)
        let connecting = try await phone.connect(to: server, with: login.session)
        await login.line.allow(4)
        try await connecting.matchSuggested(orTo: "Cellar")
        #expect(connecting.problem != nil)
        await login.line.allow(nil)
        try await connecting.cancel()
        phone.model.connecting = nil
        let other = try await signIn(as: "Other").open()
        try await other.sync()
        let part = try await count(on: other)
        #expect(part > 0 && part != 326)
        try await putIn(1, of: addProduct("Bread", to: other), on: other)
        try await other.sync()

        let again = try await signIn()
        let next = try await phone.connect(to: server, with: again.session)
        try await next.matchSuggested(orTo: "Cellar")
        #expect(try !next.asked.isQuestion)
        await next.answer(food)
        #expect(next.step == .finished(hasHistory: false))
        #expect(try await seen(phone.api).counts == ["Bread": 1, "Large eggs": 84, "Tomatoes": 242])
        #expect(try await phone.api.products().parents.count == 3, "Merged and deleted there as well")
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

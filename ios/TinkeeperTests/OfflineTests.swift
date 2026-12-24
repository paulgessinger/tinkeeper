import Foundation
import Testing
@testable import Tinkeeper

@MainActor private func temporaryStore() throws -> LocalStore {
    try LocalStore(directory: .temporaryDirectory.appending(path: "OfflineTests-\(UUID())"))
}

private nonisolated func event(in parent: ParentSummary) -> StockEvent {
    StockEvent(
        id: UUID(), type: .add, productId: UUID(), productName: "A", parent: ParentRef(id: parent.id, name: parent.name),
        delta: 1, userName: "A", createdAt: .now, undoes: nil, undoneBy: nil)
}

@MainActor @Suite struct OfflineCopyTests {
    private let api = FakeAPI()

    @Test func survivesARestart() async throws {
        let file = URL.temporaryDirectory.appending(path: "copy-\(UUID()).json")
        let tin = api.addProduct("Tin", code: "4000000002741", itemsPerScan: 6, lots: [(api.pantry, "2027-01-01", 2)])
        let copy = OfflineCopy(file: file)
        let stock: Stock = try ExampleAPI.load("stock"), history: History = try ExampleAPI.load("history")
        await copy.save(stock)
        try await copy.refresh(from: api)
        await copy.save(history)

        let next = OfflineCopy(file: file)
        #expect(await next.stock?.value == stock)
        #expect(await next.history?.value == history)
        #expect(await next.parent(tin.parent.id)?.value.products.first?.lots.count == 1)
        #expect(await next.parents(matching: "par")?.value.map(\.id) == [tin.parent.id])
        let known = try #require(await next.lookUp("4000000002741"))
        #expect(known.lookup.product?.id == tin.id)
        #expect(known.lookup.itemsPerScan == 6)
        #expect(await next.lookUp("1") == nil)
    }

    @Test func onlyLoadsWhatHasChanged() async throws {
        let copy = try temporaryStore().copy
        let a = api.addParent("A"), b = api.addParent("B"), start = Date.now
        api.historyEvents = [event(in: a)]
        try await copy.refresh(from: api, now: start)
        #expect(Set(api.loadedParents) == [a.id, b.id])
        try await copy.refresh(from: api, now: start)
        #expect(api.loadedParents.count == 2)

        // The summary stays the same, so only the event tells.
        api.historyEvents.insert(event(in: b), at: 0)
        try await copy.refresh(from: api, now: start)
        #expect(api.loadedParents.dropFirst(2) == [b.id])

        api.addProduct("New", code: "1", parent: "A", lots: [(api.pantry, nil, 1)])
        try await copy.refresh(from: api, now: start)
        #expect(api.loadedParents.dropFirst(3) == [a.id])

        // More has happened than one page of the history holds.
        api.historyEvents = [event(in: a)]
        try await copy.refresh(from: api, now: start)
        #expect(api.loadedParents.count == 6)
        try await copy.refresh(from: api, now: start + 25 * 60 * 60)
        #expect(api.loadedParents.count == 8)
    }

    @Test func anInterruptedRefreshIsRepeated() async throws {
        let copy = try temporaryStore().copy
        api.addParent("A")
        api.failures[.parent] = [.lost]
        await #expect(throws: APIError.self) { try await copy.refresh(from: api) }
        #expect(await copy.parents(matching: "A") == nil)
        try await copy.refresh(from: api)
        #expect(await copy.parents(matching: "A")?.value.count == 1)
    }

    @Test func nothingIsWrittenAfterRemoving() async throws {
        let directory = URL.temporaryDirectory.appending(path: "OfflineTests-\(UUID())")
        let store = try LocalStore(directory: directory)
        store.remove()
        await store.copy.save(User(id: UUID(), name: "A", isAdmin: false))
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func anotherUserDoesNotGetIt() async throws {
        let root = URL.temporaryDirectory.appending(path: "OfflineTests-\(UUID())")
        let server = try #require(URL(string: "https://example.org"))
        let user = User(id: UUID(), name: "A", isAdmin: false)
        await LocalStore.open(server: server, user: "a", in: root)?.copy.save(user)
        #expect(await LocalStore.open(server: server, user: "a", in: root)?.copy.user?.value == user)
        #expect(await LocalStore.open(server: server, user: "b", in: root)?.copy.user == nil)
        #expect(await LocalStore.open(server: server, user: "a", in: root)?.copy.user == nil)
    }
}

@MainActor @Suite struct OfflinePageTests {
    private let api = FakeAPI()
    private let user = User(id: UUID(), name: "Saved", isAdmin: false)

    @Test func showsWhatWasSavedAndThenTheAnswer() async throws {
        let store = try temporaryStore()
        let model = AppModel(api: api, local: store)
        let saved = Date(timeIntervalSince1970: 1000)
        await store.copy.save(user, now: saved)

        let page = PageLoader<User>()
        await page.load(model, .user) { throw APIError.unreachable("No answer.") }
        #expect(page.value == user)
        #expect(page.notice == .old(saved, isOffline: true))

        let revision = model.stockRevision
        model.connectionMayBeBack()
        #expect(model.stockRevision == revision + 1)

        var new = user
        new.name = "New"
        await page.load(model, .user) { [new] in new }
        #expect(page.value == new)
        #expect(page.notice == nil)
        #expect(await store.copy.user?.value == new)
        model.connectionMayBeBack()
        #expect(model.stockRevision == revision + 1, "Nothing to load again")
    }

    @Test func doesNotWaitLongForTheServer() async throws {
        let store = try temporaryStore()
        await store.copy.save(user)
        let page = PageLoader<User>(patience: .milliseconds(1))
        let model = AppModel(api: api, local: store)
        let (answers, answer) = AsyncStream.makeStream(of: User.self)
        let load = Task {
            await page.load(model, .user) {
                for await user in answers { return user }
                throw CancellationError()
            }
        }
        while page.value == nil { try await Task.sleep(for: .milliseconds(1)) }
        #expect(page.value == user)
        guard case .old(_, isOffline: false) = page.notice else { Issue.record("Should say how old it is"); return }
        answer.yield(User(id: user.id, name: "New", isAdmin: false))
        await load.value
        #expect(page.value?.name == "New")
        #expect(page.notice == nil)
    }

    @Test func withoutACopyThereIsOnlyTheProblem() async throws {
        let page = PageLoader<User>()
        await page.load(AppModel(api: api, local: try temporaryStore()), .user) { throw APIError.unreachable("No.") }
        #expect(page.value == nil)
        #expect(page.problem != nil)
        #expect(page.notice == nil)
    }
}

@MainActor @Suite struct OfflineScanTests {
    private let api = FakeAPI()
    private let store: LocalStore

    init() throws {
        store = try temporaryStore()
    }

    /// Opens the scanner without a connection, and scans.
    private func scanOffline(_ codes: String..., mode: ScanSession.Mode = .putIn) async -> ScanSession {
        api.isUnreachable = true
        let session = ScanSession(api: api, local: store)
        await session.start()
        session.mode = mode
        for code in codes { await scan(code, in: session) }
        return session
    }

    private func scan(_ code: String, in session: ScanSession) async {
        session.scanned(code)
        await session.idle()
    }

    /// The scanner opened again with a connection.
    private func openAgain() async -> ScanSession {
        api.isUnreachable = false
        let session = ScanSession(api: api, local: store)
        await session.start()
        await session.idle()
        return session
    }

    @Test func scansWaitAndAreSentTheNextTime() async throws {
        let tin = api.addProduct("Tin", code: "1", itemsPerScan: 6)
        let session = await scanOffline("1", "9", "1")
        #expect(session.isOffline)
        #expect(session.rows.map(\.phase) == [.waiting, .waiting])
        #expect(session.rows.map(\.waitingCount) == [2, 1])
        #expect(session.rowsToLose.isEmpty)
        #expect(api.sent.isEmpty)
        session.close()
        #expect(AppModel(api: api, local: store).unsentScans == 2)

        let next = await openAgain()
        #expect(api.count(of: tin) == 12)
        #expect(api.inboxItems.map(\.code) == ["9"])
        #expect(next.unsentRows.isEmpty)
        #expect(!next.isOffline)
        #expect(store.scans.load().isEmpty)
    }

    @Test func knownProductsHaveTheirName() async throws {
        let tin = api.addProduct("Tin", code: "1", asksForExpiry: true)
        try await store.copy.refresh(from: api)
        let session = await scanOffline("1", "9")
        #expect(session.rows.map(\.product?.id) == [nil, tin.id])
        #expect(session.rows[1].parent?.id == tin.parent.id)
        #expect(session.rows[1].wantsExpiry)
        #expect(!session.rows[0].isUnknown, "It is not known whether it is new")
    }

    @Test func datesAreKept() async throws {
        let tin = api.addProduct("Tin", code: "1")
        let date = try #require(LocalDate("2027-03-31")), other = try #require(LocalDate("2027-04-30"))
        let session = await scanOffline("1")
        session.dateRead(date)
        await scan("1", in: session)
        #expect(session.rows.map(\.readDate) == [nil, date])
        session.setExpiry(of: session.rows[0], to: other)
        session.close()
        _ = await openAgain()
        #expect(Set(api.stockLots(of: tin).map(\.expiresOn)) == [date, other])
    }

    /// The label of a shop can be read before the server has said what its barcode is.
    @Test func labelsAreKept() async throws {
        let code = "2010694000970", date = try #require(LocalDate("2027-03-31"))
        api.unknown(code, .shopInternal)
        let session = await scanOffline(code)
        #expect(session.rows[0].phase == .waiting)
        session.labelRead(.init(weight: 345, expiresOn: date, text: ["Schinken"]))
        session.close()
        let row = try #require(await openAgain().rows.first)
        #expect(row.phase == .shopInternal)
        #expect(row.readWeight == 345)
        #expect(row.readDate == date)
        #expect(row.labelText == ["Schinken"])
    }

    @Test func countsCanBeChangedWhileWaiting() async {
        let tin = api.addProduct("Tin", code: "1")
        let session = await scanOffline("1", "2")
        session.changeCount(of: session.rows[1], by: 2)
        session.changeCount(of: session.rows[0], by: -1)
        #expect(session.rows.count == 1)
        #expect(session.itemCount == 3)
        session.close()
        _ = await openAgain()
        #expect(api.count(of: tin) == 3)
        #expect(api.inboxItems.isEmpty)
    }

    @Test func askingWorksWithoutAConnection() async {
        let tin = api.addProduct("Tin", code: "1", lots: [(api.pantry, nil, 3)])
        let session = await scanOffline("1", mode: .ask)
        #expect(session.rows[0].phase == .asking)
        #expect(session.rowsToLose.count == 1)
        session.choose(.takeOut, for: session.rows[0])
        await session.idle()
        #expect(session.rows[0].phase == .waiting)
        #expect(session.rowsToLose.isEmpty)
        session.close()
        _ = await openAgain()
        #expect(api.count(of: tin) == 2)
    }

    @Test func putInAfterAskingIsLookedUpFirst() async {
        let tin = api.addProduct("Tin", code: "1")
        let session = await scanOffline("1", mode: .ask)
        api.isUnreachable = false
        await session.reconnect()
        session.choose(.putIn, for: session.rows[0])
        await session.idle()
        #expect(api.count(of: tin) == 1)
        #expect(api.inboxItems.isEmpty)
    }

    @Test func theLotIsChosenOnceThereIsAConnection() async throws {
        let tin = api.addProduct("Tin", code: "1", lots: [(api.pantry, nil, 1), (api.cellar, nil, 1)])
        await scanOffline("1", mode: .takeOut).close()
        let session = await openAgain()
        let row = try #require(session.rowChoosingLot)
        session.choose(try #require(row.product?.lots.first), for: row)
        await session.idle()
        #expect(api.count(of: tin) == 1)
    }

    @Test func sentOnceTheConnectionIsBack() async {
        let tin = api.addProduct("Tin", code: "1")
        let session = await scanOffline("1")
        await session.reconnect()
        #expect(session.isOffline)
        #expect(api.log.count { $0 == .lookUp } == 0, "One question is enough")
        api.isUnreachable = false
        await session.reconnect()
        await session.idle()
        #expect(session.rows.map(\.phase) == [.counting])
        #expect(api.count(of: tin) == 1)
    }

    /// The app was closed after sending, before the answer came.
    @Test func nothingIsCountedTwice() async {
        let tin = api.addProduct("Tin", code: "1")
        api.failures[.send] = [.answerLost]
        api.failures[.addToInbox] = [.answerLost]
        let session = ScanSession(api: api, local: store)
        await session.start()
        session.mode = .putIn
        await scan("1", in: session)
        await scan("9", in: session)
        #expect(session.rowsToLose.isEmpty)
        // Not closed: that is how it is if the app is ended.
        let next = await openAgain()
        #expect(api.count(of: tin) == 1)
        #expect(api.inboxItems.count == 1)
        #expect(Set(api.sent.map(\.id)).count == 1)
        #expect(next.unsentRows.isEmpty)
    }

    @Test func savedBeforeItIsSent() async {
        let tin = api.addProduct("Tin", code: "1")
        let session = ScanSession(api: api, local: store)
        await session.start()
        session.mode = .putIn
        api.isHeld = true
        session.scanned("1")
        while api.sent.isEmpty {
            api.release()
            await Task.yield()
        }
        let pending = store.scans.load().first?.progress?.pending
        #expect(pending == .event(api.sent[0], delta: 1))
        await session.idle()
        #expect(store.scans.load().isEmpty)
        #expect(api.count(of: tin) == 1)
    }

    /// Each has its own weight, so they are counted together only while they wait.
    @Test func weighedOnesGetALineEachOnceTheyAreSent() async throws {
        let bag = api.addProduct("Bag", code: "1", asksForWeight: true)
        await scanOffline("1", "1").close()
        #expect(store.scans.load().map(\.scans) == [2])
        let next = await openAgain()
        #expect(next.rows.map(\.wantsWeight) == [true, true])
        #expect(next.rows.map(\.target.count) == [1, 1])
        #expect(api.count(of: bag) == 2)
        #expect(store.scans.load().isEmpty)
    }

    @Test func aWeightIsKept() async throws {
        let bag = api.addProduct("Bag", code: "1", asksForWeight: true)
        let session = ScanSession(api: api, local: store)
        await session.start()
        session.mode = .putIn
        await scan("1", in: session)
        api.isUnreachable = true
        session.setWeight(of: session.rows[0], to: 500)
        await session.idle()
        session.close()
        let next = ScanSession(api: api, local: store)
        #expect(next.rows.map(\.weight) == [500])
        #expect(next.rows.map(\.canBeWeighed) == [true])
        api.isUnreachable = false
        await next.start()
        await next.idle()
        #expect(api.stockLots(of: bag).map(\.weight) == [500])
        #expect(api.count(of: bag) == 1)
    }

    @Test func aClosedScannerSendsNothingMore() async {
        api.addProduct("Tin", code: "1")
        let session = await scanOffline("1")
        session.close()
        api.isUnreachable = false
        await session.reconnect()
        await session.idle()
        #expect(api.sent.isEmpty)
        #expect(store.scans.load().count == 1)
    }

    /// Closed while the first answer was still on its way.
    @Test func closingBeforeItHasOpenedSendsNothing() async throws {
        let bag = api.addProduct("Bag", code: "1", asksForWeight: true)
        let session = ScanSession(api: api, local: store)
        await session.start()
        session.mode = .putIn
        await scan("1", in: session)
        api.isUnreachable = true
        session.setWeight(of: session.rows[0], to: 500)
        await session.idle()
        session.close()

        api.isUnreachable = false
        api.isHeld = true
        let hasty = ScanSession(api: api, local: store)
        let calls = api.log.count
        let opening = Task { await hasty.start() }
        while api.log.count == calls { await Task.yield() }
        hasty.close()
        api.release()
        await opening.value
        await hasty.idle()

        _ = await openAgain()
        #expect(api.count(of: bag) == 1)
        #expect(api.stockLots(of: bag).map(\.weight) == [500])
    }

    /// The first answer came while the same product was looked up again.
    @Test(arguments: [ScanSession.Mode.putIn, .takeOut])
    func scanningWhileItOpensCountsOnce(mode: ScanSession.Mode) async throws {
        let tin = api.addProduct("Tin", code: "1", lots: [(api.pantry, nil, 10)])
        let session = ScanSession(api: api, local: store)
        session.mode = mode
        await scan("1", in: session)
        api.isHeld = true
        let calls = api.log.count
        let opening = Task { await session.start() }
        while api.log.count == calls { await Task.yield() }
        // Only this answer comes, and the lookup is held.
        session.scanned("1")
        while api.log.count == calls + 1 { await Task.yield() }
        api.releaseFirst()
        await opening.value
        api.release()
        await session.idle()
        #expect(session.itemCount == 2)
        #expect(api.count(of: tin) == (mode == .putIn ? 12 : 8))
    }

    // MARK: Written by another version of the app

    /// Changes the file as if another version had written it.
    private func rewrite(version: Int = ScanStore.version, _ edit: (inout [[String: Any]]) -> Void) throws {
        let data = try Data(contentsOf: store.scans.file)
        var content = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var scans = try #require(content["scans"] as? [[String: Any]])
        edit(&scans)
        content["scans"] = scans
        content["version"] = version
        try JSONSerialization.data(withJSONObject: content).write(to: store.scans.file)
    }

    @Test(arguments: [ScanStore.version, ScanStore.version + 1])
    func unreadableDetailsDoNotLoseAScan(version: Int) async throws {
        let tin = api.addProduct("Tin", code: "1")
        try await store.copy.refresh(from: api)
        let date = try #require(LocalDate("2027-03-31"))
        let session = await scanOffline("1", "9")
        session.setExpiry(of: session.rows[1], to: date)
        session.changeCount(of: session.rows[1], by: 1)
        session.close()
        try rewrite(version: version) { $0[1]["product"] = "something else" }

        _ = await openAgain()
        #expect(api.stockLots(of: tin).map(\.count) == [2])
        #expect(api.stockLots(of: tin).map(\.expiresOn) == [date])
        #expect(api.inboxItems.map(\.code) == ["9"])
    }

    @Test func whatMayHaveBeenSentIsNotSentWithoutAsking() async throws {
        let tin = api.addProduct("Tin", code: "1", itemsPerScan: 6)
        api.failures[.send] = [.answerLost]
        let session = ScanSession(api: api, local: store)
        await session.start()
        session.mode = .putIn
        await scan("1", in: session)
        try rewrite { scans in
            var progress = scans[0]["progress"] as? [String: Any]
            progress?["pending"] = ["other": 1]
            scans[0]["progress"] = progress
        }

        let next = await openAgain()
        #expect(api.sent.count == 1)
        let row = try #require(next.rows.first)
        #expect(row.phase == .asking)
        #expect(row.scannedItems == 6)
        #expect(row.notice != nil)
        // Another scan is certainly new, so they stay apart.
        next.mode = .ask
        await scan("1", in: next)
        #expect(next.rows.count == 2)
        #expect(ScanSession(api: api, local: store).rows.last?.notice != nil, "Still known after a restart")

        next.choose(.putIn, for: row)
        await next.idle()
        #expect(row.notice == nil)
        #expect(api.count(of: tin) == 12, "Six had arrived, and the user has said to put in six")
    }

    @Test func oneUnreadableScanDoesNotTakeTheOthersWithIt() async throws {
        await scanOffline("1", "2").close()
        try rewrite { $0[0] = ["nonsense": true] }
        #expect(store.scans.load().map(\.code) == ["1"])
    }

    @Test func requestsSurviveSaving() throws {
        let id = UUID(), other = UUID(), third = UUID()
        let requests: [EventRequest] = [
            .add(id: id, productId: other, locationId: third, expiresOn: LocalDate("2027-01-01"), count: 2),
            .add(id: id, productId: other, locationId: third, expiresOn: nil, weight: 500, count: 2),
            .setWeight(id: id, lotId: other, weight: 480, count: 1),
            .setWeight(id: id, lotId: other, weight: nil, count: 1),
            .use(id: id, lotId: other, count: 1), .discard(id: id, lotId: other, count: 1),
            .move(id: id, lotId: other, locationId: third, count: 1),
            .setExpiry(id: id, lotId: other, expiresOn: nil, count: 1), .correct(id: id, lotId: other, delta: -1),
            .undo(id: id, eventId: other),
        ]
        #expect(try JSONDecoder().decode([EventRequest].self, from: JSONEncoder().encode(requests)) == requests)
    }
}

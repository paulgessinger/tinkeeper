import Foundation
import TinkeeperRules

/// Something that the pages do not find out by themselves
nonisolated enum Happening: Equatable {
    /// A change was made here, and waits to be sent.
    case queued
    /// The server has answered some of them.
    case sent
    /// The server has sent something.
    case news
}

/// How far syncing got.
nonisolated struct SyncState: Equatable {
    /// Nil before the first time
    var syncedAt: Date?
    /// Changes the server has not answered
    var unsent = 0
    var refused: [RefusedChange] = []
}

/// Syncing with a server, see "Syncing" in `api/README.md`.
extension LocalAPI {
    private static let commandsAtOnce = 100
    /// The server takes 32 kB.
    private static let bytesAtOnce = 30_000
    private static let missedAtOnce = 20
    /// How long scans do not wait for a server that did not answer.
    private static let patience: TimeInterval = 30

    func syncState() throws -> SyncState {
        let file = try openFile()
        return try SyncState(syncedAt: file.server().syncedAt, unsent: file.unsent(), refused: file.refused())
    }

    /// Sends what is in the queue, and gets what everybody has changed. One at a time: what comes up meanwhile is part
    /// of another round, which everybody waits for.
    func sync() async throws {
        guard let server else { return }
        if let running {
            asksAgain = true
            return try await running.value
        }
        let task = Task {
            defer { running = nil }
            repeat {
                asksAgain = false
                try await exchange(with: server)
            } while asksAgain
        }
        running = task
        try await task.value
    }

    private func exchange(with server: ServerAPI) async throws {
        var delays = 0
        // Not what makes no sense to send again
        var sendsCommands = true
        while true {
            let file = try openFile()
            let commands = sendsCommands ? Self.part(of: try file.commands(limit: Self.commandsAtOnce)) : []
            let answer: SyncAnswer
            do {
                answer = try await server.sync(position: file.server().position, commands: commands)
            } catch let SyncError.busy(seconds) where delays < 3 {
                delays += 1
                try await Task.sleep(for: .seconds(seconds))
                continue
            } catch {
                if (error as? APIError)?.isUnreachable == true { unreachableAt = now() }
                throw error
            }
            unreachableAt = nil
            try takeOver(answer)
            if answer.needsUpdate { sendsCommands = false }
            if answer.position.hasMore { continue }
            guard sendsCommands else { throw SyncError.needsUpdate }
            let isStuck = !commands.isEmpty && answer.results.isEmpty
            if try isStuck || file.unsent() == 0 { break }
        }
        try await askForMissed(server)
    }

    /// As many of them as fit into one request.
    private static func part(of commands: [String]) -> [String] {
        var bytes = 0
        let count = commands.prefix { command in
            bytes += command.utf8.count + 1
            return bytes <= bytesAtOnce
        }.count
        return Array(commands.prefix(max(1, count)))
    }

    private func takeOver(_ answer: SyncAnswer) throws {
        let file = try openFile()
        let names = try answer.results.contains { $0.refusal != nil } ? household() : nil
        let refused = try answer.results.compactMap { result -> RefusedChange? in
            guard let refusal = result.refusal, let names, let text = try file.command(result.id) else { return nil }
            var change = try refusedChange(read(text), refusal, in: names.home)
            if refusal.code == "not_found", let id = change.command.content.usedLocationId {
                change.isLocationGone = try names.home.location(id: id) == nil
                    || answer.rows.contains { try Self.isGone(id, in: $0) }
            }
            return change
        }
        let known = open?.confirmed
        var new: Open?
        let isDone = try file.takeOver(answer, refused: refused, now: now()) { server in
            let confirmed: Household = if let known, !server.startsOver {
                try known.after(rows: server.news, change: server.change).withoutHistory()
            } else {
                try Household(rows: server.rows(), change: server.change)
            }
            let shown = try Self.replay(server, on: confirmed, userId: answer.userId)
            new = Open(
                file: file, userId: answer.userId, home: shown?.household.withoutHistory() ?? confirmed,
                confirmed: confirmed, seen: server.change)
            return (shown?.rows ?? [], shown?.household.change() ?? server.change)
        }
        if !answer.rows.isEmpty || !answer.results.isEmpty || answer.startsOver { hasNews = true }
        if !answer.results.isEmpty { happened.yield(.sent) }
        guard isDone, let new else { return }
        open = new
        // Most of the time there is none.
        if hasNews { happened.yield(.news) }
        hasNews = false
    }

    private static func isGone(_ locationId: UUID, in row: String) throws -> Bool {
        struct Line: Decodable {
            struct Row: Decodable {
                let id: UUID?
                let thing: String?
            }
            let table: String
            let row: Row
        }
        let line = try JSONDecoder.tinkeeper.decode(Line.self, from: Data(row.utf8))
        return line.table == "gone" && line.row.thing == "location" && line.row.id == locationId
    }

    /// The queue on top of what the server says. Nil if there is nothing in it.
    private static func replay(
        _ server: HouseholdFile.Confirmed, on confirmed: Household, userId: UUID
    ) throws -> Replayed? {
        guard !server.commands.isEmpty else { return nil }
        struct Seen: Decodable { let seen: Int64? }
        // What happened since the phone made them decides what they do.
        let oldest = try server.commands.map {
            try JSONDecoder.tinkeeper.decode(Seen.self, from: Data($0.utf8)).seen ?? 0
        }.min() ?? 0
        let events = try server.events(confirmed.needed(commands: server.commands), oldest)
        return try confirmed.adding(rows: events)
            .replay(commands: server.commands, userId: userId, deviceId: server.deviceId)
    }

    func refusedChange(
        _ command: Command, _ refusal: SyncAnswer.Refusal, in home: Household
    ) throws -> RefusedChange {
        let content = command.content
        var change = RefusedChange(command: command, refusal: refusal)
        func named(parent id: UUID) -> String? {
            let detail: ParentDetail? = try? read(home.parent(id: home.currentParent(id: id)))
            return detail?.parent.name
        }
        if let id = content.eventId, let event = try? events([id]).first {
            change.name = event.productName
        } else if let id = content.lot?.productId ?? content.productId,
                  let product: Product = try home.product(id: id).map({ try read($0) }) {
            change.name = StockText.name(of: product)
            change.parentId = product.parent.id
            change.barcodes = product.barcodes
        } else if let id = content.parentId {
            change.name = named(parent: id)
        } else if let id = content.itemId, let item: InboxItem = try home.inboxItem(id: id).map({ try read($0) }) {
            change.name = item.info?.name ?? item.code
        }
        change.name = change.name ?? content.name ?? content.edits?.name ?? content.code
        change.otherName = content.intoId.flatMap(named)
        change.locationName = try content.locationId.flatMap { try locationName($0, in: home) }
        return change
    }

    /// As others know it: here, it can have got another name or be deleted already.
    private func locationName(_ id: UUID, in home: Household) throws -> String? {
        struct Line: Decodable { let row: Location }
        if let row = try openFile().row("location", id, isConfirmed: true) {
            let line: Line = try read(row)
            return line.row.name
        }
        let location: Location? = try home.location(id: id).map { try read($0) }
        return location?.name
    }

    // MARK: Refused changes

    func forget(_ changes: [RefusedChange]) throws { try openFile().forget(refused: changes.map(\.id)) }

    /// Takes it from this lot instead, or as many of it as there are. The rest stays in the list.
    func perform(_ change: RefusedChange, with lot: Lot) async throws -> EventResult? {
        guard let (kind, count, amount) = change.removal else { return nil }
        let taken = min(count, lot.count)
        let result = try await send(kind.request(of: lot, count: taken, amount: amount))
        let file = try openFile()
        if let rest = change.without(taken) { try file.replace(refused: rest) } else { try file.forget(refused: [change.id]) }
        return result
    }

    /// Its product was deleted meanwhile, so it has to be sorted out again.
    func sortOut(_ change: RefusedChange) async throws {
        guard let item = change.inboxItem else { return }
        _ = try await addToInbox(item)
        try forget([change])
    }

    // MARK: What only the server knows

    /// `here` is what this phone knows. Without a connection, that has to do.
    func lookUp(_ here: BarcodeLookup, at server: ServerAPI) async throws -> BarcodeLookup {
        if let unreachableAt, now().timeIntervalSince(unreachableAt) < Self.patience {
            try openFile().save(lookup: nil, of: here.code, now: now())
            return here
        }
        do {
            let found = try await server.lookUp(here.code)
            if found.status == .known {
                // Somebody else has just added it.
                do { try await sync() } catch APIError.signedOut { throw APIError.signedOut } catch {}
            } else {
                try save(found)
            }
            return try lookUpHere(here.code)
        } catch let error as APIError where error.isUnsure {
            if error.isUnreachable { unreachableAt = now() }
            try openFile().save(lookup: nil, of: here.code, now: now())
            return here
        }
    }

    func save(_ found: BarcodeLookup) throws {
        struct Line: Encodable {
            struct Row: Encodable {
                let code: String
                let info: ProductInfo?
            }
            let table = "record"
            let row: Row
        }
        guard found.status == .found || found.status == .notFound else { return }
        let row = try Self.write(Line(row: .init(code: found.code, info: found.info)))
        try openFile().save(lookup: row, of: found.code, now: now())
        guard let open else { return }
        self.open?.home = try open.home.adding(rows: [row])
        self.open?.confirmed = try open.confirmed?.adding(rows: [row])
    }

    /// Barcodes that were scanned without a connection, for the names in the inbox.
    private func askForMissed(_ server: ServerAPI) async throws {
        let codes = try openFile().missedLookups().filter { !askedInVain.contains($0) }.prefix(Self.missedAtOnce)
        guard !codes.isEmpty else { return }
        for code in codes {
            // Once is enough. Nothing depends on it.
            askedInVain.insert(code)
            guard let found = try? await server.lookUp(code) else { break }
            try save(found)
        }
        happened.yield(.news)
    }

    /// For what is only possible with a connection. The server has to know what was changed here before, and this phone
    /// what comes out of it.
    func online<T: Sendable>(_ ask: @Sendable (ServerAPI) async throws -> T) async throws -> T {
        guard let server else { throw Self.notFound }
        try await sync()
        let answer = try await ask(server)
        // It is done, so a problem now is one of the next time.
        try? await sync()
        return answer
    }
}

/// Only the server can match them.
extension LocalAPI: ReceiptsAPI {
    func canReadReceipts() async -> Bool { await server?.canReadReceipts() ?? false }

    func readReceipt(_ request: ReceiptCreate) async throws -> ReceiptDetail {
        try await online { try await $0.readReceipt(request) }
    }

    func receipt(_ id: UUID) async throws -> ReceiptDetail { try await online { try await $0.receipt(id) } }

    func openReceipts() async throws -> [ReceiptSummary] { try await online { try await $0.openReceipts() } }

    func putIn(_ request: ReceiptPutIn, on receiptId: UUID) async throws -> ReceiptDetail {
        try await online { try await $0.putIn(request, on: receiptId) }
    }

    func setNotFood(_ isNotFood: Bool, line lineId: UUID, on receiptId: UUID) async throws -> ReceiptDetail {
        try await online { try await $0.setNotFood(isNotFood, line: lineId, on: receiptId) }
    }
}

nonisolated extension TinkeeperAPI {
    /// Nil without a server.
    var receipts: (any ReceiptsAPI)? {
        if let local = self as? LocalAPI, local.isAlone { return nil }
        return self as? any ReceiptsAPI
    }
}

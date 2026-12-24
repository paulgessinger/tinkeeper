import Foundation
import GRDB
import TinkeeperRules

/// A household without a server on its way to one, see "Connecting a server" in `docs/plans/local-mode.md`.
///
/// It stays complete and in use until the server has everything. Two databases take part: the file of this household has
/// the commands as the server gets them (`prepared`), and the file of the server gets them into its queue, where they
/// are sent like all others.
nonisolated struct Connection: Equatable {
    let server: URL
    /// What the locations here are there. They stay the same once commands were prepared.
    var places: [UUID: UUID] = [:]
    /// Otherwise only what is there now is sent.
    var hasHistory = true
    /// See `prepare` in `rules/src/connect.rs`.
    var renaming: UUID?
    /// The server has everything. The household here is out of date from then on.
    var isFinished = false
}

nonisolated enum Beginning {
    case starts
    /// Some of it is there already.
    case resumes
    /// There is something in it that did not come from here.
    case occupied
}

/// A location that needs one on the server.
nonisolated struct PlaceToMatch: Decodable, Equatable, Identifiable {
    let id: UUID
    let name: String
    /// How many items are there.
    let count: Int
    /// The one on the server with the same name
    let same: UUID?
}

/// What the server does not have, although it has answered everything.
nonisolated struct Shortfall: Equatable {
    /// Of a product that nobody else has touched
    struct Difference: Decodable, Equatable, Identifiable {
        let productId: UUID
        let name: String
        let here: Int
        let there: Int
        var id: UUID { productId }
    }

    var refused: [RefusedChange]
    var differences: [Difference]
}

nonisolated enum Ending: Equatable {
    /// From here on the household on this phone is not used any more, and can be deleted.
    case finished
    /// Something was changed on this phone that is not prepared.
    case changed
    case incomplete(Shortfall)
}

/// A barcode that this phone has looked up by itself.
nonisolated struct OwnLookup {
    let code: String
    let row: String
    let askedAt: Date
}

// MARK: The household on this phone

extension LocalAPI {
    /// Of the household in this file, if there is one. For starting the app.
    nonisolated static func connection(at url: URL) -> Connection? {
        guard exists(at: url), let file = try? HouseholdFile(url) else { return nil }
        defer { try? file.close() }
        return try? file.connection()
    }

    func connection() throws -> Connection? { try openFile().connection() }

    /// What the server has decides how to go on. With `renames`, it has refused the commands before, and never forgets
    /// that.
    func begin(at server: URL, with home: Household, renames: Bool = false) throws -> Beginning {
        let file = try openFile()
        if try home.hasAnyOf(commands: file.prepared()) {
            // The same household can have another address by now.
            try file.moveConnection(to: server)
            return .resumes
        }
        // Without any place in use, there is nothing here either.
        guard try home.isEmpty() || places(on: home).isEmpty else { return .occupied }
        // Nothing has arrived there, so everything can still be decided again.
        try file.startConnection(to: server, renaming: renames ? UUID() : file.connection()?.renaming)
        return .starts
    }

    func hasArrived(on home: Household) throws -> Bool { try home.hasAnyOf(commands: openFile().prepared()) }

    func startConnection(to server: URL) throws { try openFile().startConnection(to: server) }

    /// Those that were not matched before, or with one that is gone. What the server has answered (`settled`) needs
    /// none.
    func placesToMatch(on server: Household, settled: Set<UUID> = []) throws -> [PlaceToMatch] {
        let known = try openFile().connection()?.places ?? [:]
        return try places(on: server, settled: settled).filter { known[$0.id].flatMap(server.location) == nil }
    }

    private func places(on server: Household, settled: Set<UUID> = []) throws -> [PlaceToMatch] {
        let open = try household()
        return try read(open.home.placesToMatch(queue: open.file.commands(without: settled), server: server))
    }

    /// Of what is not prepared yet. Afterwards it is too late.
    func codesToLookUp() throws -> [String] {
        let open = try household(), new = try open.file.unprepared().commands
        return try new.isEmpty ? [] : open.home.codesToLookUp(queue: new)
    }

    /// Gives everything that was changed since the last time its final form, before any of it is sent. Returns all of
    /// it, or nil if a location is needed meanwhile that is not matched.
    ///
    /// If a location was deleted on the server that something still needs, all of it gets a new form. What the server
    /// has answered (`settled`) is not sent again, so that does not matter.
    func prepare(for server: Household, places: [UUID: UUID], settled: Set<UUID> = []) throws -> [String]? {
        let open = try household()
        guard let connection = try open.file.connection() else { throw Self.notFound }
        var all = connection.places
        for place in try placesToMatch(on: server, settled: settled) {
            guard let there = places[place.id], server.location(id: there) != nil else { return nil }
            all[place.id] = there
        }
        let startsOver = try connection.hasHistory
            && server.lacksLocationsOf(commands: open.file.prepared(without: settled))
        let new = try open.file.unprepared(all: startsOver), done = try startsOver ? [] : open.file.prepared()
        guard !new.commands.isEmpty else { return done }
        let prepared = try Self.asking {
            try open.home.prepare(
                queue: new.commands, done: done, server: server, places: all, now: time, renaming: connection.renaming)
        }
        try open.file.save(
            prepared: identified(prepared.commands), until: new.until, places: all, hasHistory: prepared.hasHistory,
            startingOver: startsOver)
        return done + prepared.commands
    }

    private func identified(_ commands: [String]) throws -> [(id: UUID, text: String)] {
        struct Command: Decodable { let id: UUID }
        return try commands.map { text in
            let command: Command = try read(text)
            return (command.id, text)
        }
    }

    /// What Open Food Facts has said about products of this household.
    func ownLookups() throws -> [OwnLookup] {
        let open = try household(), codes = try Set(open.home.codesToLookUp(queue: open.file.commands()))
        return try open.file.records().filter { $0.product != nil && codes.contains($0.code) }.map {
            try OwnLookup(
                code: $0.code, row: openFoodFactsRow(code: $0.code, product: $0.product), askedAt: $0.askedAt)
        }
    }

    /// Only if the `server` has everything, or if somebody has `accepted` what is missing. It has answered everything,
    /// and `refused` some of it. `touched` are the products that others have changed the stock of.
    func finishConnection(
        with server: Household, touched: [UUID], refused: [RefusedChange], accepted: Shortfall? = nil
    ) throws -> Ending {
        let open = try household()
        guard try open.file.unprepared().commands.isEmpty else { return .changed }
        let shortfall = try Shortfall(
            refused: refused.map { try named($0, in: open.home) },
            differences: read(open.home.differences(server: server, touched: touched)))
        guard shortfall.refused.isEmpty && shortfall.differences.isEmpty || shortfall == accepted else {
            return .incomplete(shortfall)
        }
        guard try open.file.finishConnection(now: now()) else { return .changed }
        try close()
        return .finished
    }

    /// The server may not even have the product that this is about.
    private func named(_ change: RefusedChange, in home: Household) throws -> RefusedChange {
        let here = try refusedChange(change.command, change.refusal, in: home)
        var named = change
        named.name = here.name ?? change.name
        named.otherName = here.otherName ?? change.otherName
        if named.barcodes.isEmpty { named.barcodes = here.barcodes }
        return named
    }

    func removeConnection() throws { try openFile().removeConnection() }
}

// MARK: The file of the server

extension LocalAPI {
    /// What the server has now, with what waits here to be sent.
    func latest() async throws -> Household {
        try await sync()
        return try current()
    }

    func current() throws -> Household { try household().home }

    /// Puts the commands into the queue, apart from those that were there before. False if that is all of them.
    func take(_ commands: [String]) throws -> Bool { try openFile().take(identified(commands)) }

    /// The opposite, for those that the server has not answered. With `all`, the others can be taken again too.
    func withdraw(all: Bool = false) throws { try openFile().withdraw(all: all) }

    /// Those of them that the server has answered
    func settled() throws -> Set<UUID> { try openFile().settled() }

    /// And refused
    func refusedOfPhone() throws -> [RefusedChange] {
        let file = try openFile(), ids = try file.settled()
        return try file.refused().filter { ids.contains($0.id) }
    }

    /// Whether it has refused some, and none is on its way any more.
    func wasRefused() throws -> Bool { try !refusedOfPhone().isEmpty && !openFile().isSending() }

    /// With better names
    func replace(_ refused: [RefusedChange]) throws {
        for change in refused { try openFile().replace(refused: change) }
    }

    /// Products that others have put in or taken out
    func touched() throws -> [UUID] { try openFile().touched() }

    /// For the names and pictures of what the server could not look up now.
    func keep(_ lookups: [OwnLookup]) throws { try openFile().keep(lookups) }

    /// Lets the server find out what it can about these barcodes. Nothing depends on what it says.
    func ask(for codes: some Sequence<String> & Sendable) async throws {
        guard let server else { return }
        let missing = try codes.filter { try lookUpHere($0).status == .unavailable }
        try await withThrowingTaskGroup { group in
            for code in missing {
                group.addTask { () -> BarcodeLookup? in
                    do {
                        return try await server.lookUp(code)
                    } catch let error as APIError where error != .signedOut && !error.isUnreachable {
                        return nil
                    }
                }
            }
            for try await found in group.compactMap(\.self) { try save(found) }
        }
    }
}

// MARK: The database

nonisolated extension HouseholdFile {
    func connection() throws -> Connection? {
        try read { db in
            guard let row = try GRDB.Row.fetchOne(db, sql: "SELECT * FROM connection"),
                  let server = URL(string: row["server"]) else { return nil }
            let places: String = row["places"], finishedAt: Date? = row["finished_at"]
            return try Connection(
                server: server,
                places: JSONDecoder.tinkeeper.decode([UUID: UUID].self, from: Data(places.utf8)),
                hasHistory: row["has_history"], renaming: (row["renaming"] as String?).flatMap(UUID.init),
                isFinished: finishedAt != nil)
        }
    }

    /// Forgets another one.
    func startConnection(to server: URL, renaming: UUID? = nil) throws {
        try write { db in
            try Self.removeConnection(db)
            try db.execute(
                sql: """
                    INSERT INTO connection (id, server, places, has_history, prepared_until, renaming)
                    VALUES (1, ?, '[]', 1, 0, ?)
                    """,
                arguments: [server.absoluteString, renaming?.key])
        }
    }

    func moveConnection(to server: URL) throws {
        try write { try $0.execute(sql: "UPDATE connection SET server = ?", arguments: [server.absoluteString]) }
    }

    func removeConnection() throws { try write(Self.removeConnection) }

    private static func removeConnection(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM connection")
        try db.execute(sql: "DELETE FROM prepared")
    }

    func prepared(without ids: Set<UUID> = []) throws -> [String] { try commands(of: "prepared", without: ids) }

    /// All of the queue, except for these.
    func commands(without ids: Set<UUID>) throws -> [String] { try commands(of: "queue", without: ids) }

    private func commands(of table: String, without ids: Set<UUID>) throws -> [String] {
        try read { db in
            try String.fetchAll(
                db,
                sql: "SELECT command FROM \(table) WHERE id NOT IN (SELECT value FROM json_each(?)) ORDER BY position",
                arguments: [Self.json(ids.map(\.key))])
        }
    }

    /// The commands of the queue that are not prepared, or `all` of them, and where they end.
    func unprepared(all: Bool = false) throws -> (commands: [String], until: Int64) {
        try read { db in
            let start = try all ? 0 : Int64.fetchOne(db, sql: "SELECT prepared_until FROM connection") ?? 0
            let rows = try GRDB.Row.fetchAll(
                db, sql: "SELECT position, command FROM queue WHERE position > ? ORDER BY position", arguments: [start])
            return (rows.map { $0["command"] }, rows.last?["position"] ?? start)
        }
    }

    func save(
        prepared: [(id: UUID, text: String)], until: Int64, places: [UUID: UUID], hasHistory: Bool,
        startingOver: Bool = false
    ) throws {
        try write { db in
            if startingOver { try db.execute(sql: "DELETE FROM prepared") }
            for command in prepared {
                try db.execute(
                    sql: "INSERT INTO prepared (id, command) VALUES (?, ?)", arguments: [command.id.key, command.text])
            }
            try db.execute(
                sql: "UPDATE connection SET places = ?, prepared_until = ?, has_history = has_history AND ?",
                arguments: [Self.json(places), until, hasHistory])
        }
    }

    func finishConnection(now: Date) throws -> Bool {
        var isDone = false
        try write { db in
            try db.execute(
                sql: """
                    UPDATE connection SET finished_at = ?
                    WHERE prepared_until = (SELECT COALESCE(MAX(position), 0) FROM queue)
                    """,
                arguments: [now])
            isDone = db.changesCount == 1
        }
        return isDone
    }

    func records() throws -> [Record] {
        try read { try GRDB.Row.fetchAll($0, sql: "SELECT * FROM records").map(Record.init) }
    }

    func take(_ commands: [(id: UUID, text: String)]) throws -> Bool {
        var isAnyNew = false
        try write { db in
            for command in commands {
                try db.execute(sql: "INSERT OR IGNORE INTO imported (id) VALUES (?)", arguments: [command.id.key])
                guard db.changesCount == 1 else { continue }
                isAnyNew = true
                try db.execute(
                    sql: "INSERT INTO queue (id, command) VALUES (?, ?)", arguments: [command.id.key, command.text])
            }
        }
        return isAnyNew
    }

    func withdraw(all: Bool) throws {
        try write { db in
            let waiting = try Self.json(
                String.fetchAll(db, sql: "SELECT id FROM imported WHERE id IN (SELECT id FROM queue)"))
            for table in ["queue", "imported"] {
                try db.execute(
                    sql: "DELETE FROM \(table) WHERE id IN (SELECT value FROM json_each(?))", arguments: [waiting])
            }
            guard all else { return }
            try db.execute(sql: "DELETE FROM refused WHERE id IN (SELECT id FROM imported)")
            try db.execute(sql: "DELETE FROM imported")
        }
    }

    func settled() throws -> Set<UUID> {
        try read { db in
            let sql = "SELECT id FROM imported WHERE id NOT IN (SELECT id FROM queue)"
            return try Set(String.fetchAll(db, sql: sql).compactMap(UUID.init))
        }
    }

    func isSending() throws -> Bool {
        try read { db in
            let sql = "SELECT EXISTS (SELECT 1 FROM imported WHERE id IN (SELECT id FROM queue))"
            return try Bool.fetchOne(db, sql: sql) ?? false
        }
    }

    /// Of the history, everything is there, and events have the ids of their commands.
    func touched() throws -> [UUID] {
        try read { db in
            let sql = "SELECT DISTINCT product_id FROM events WHERE id NOT IN (SELECT id FROM imported)"
            return try String.fetchAll(db, sql: sql).compactMap(UUID.init)
        }
    }

    func keep(_ lookups: [OwnLookup]) throws {
        try write { db in
            for lookup in lookups {
                try db.execute(
                    sql: """
                        INSERT INTO lookups (code, row, asked_at, is_own)
                        SELECT ?, ?, ?, 1 WHERE NOT EXISTS (
                            SELECT 1 FROM rows WHERE kind = 'record' AND id = ? AND NOT is_own)
                        ON CONFLICT DO UPDATE SET row = excluded.row, is_own = 1 WHERE row IS NULL
                        """,
                    arguments: [lookup.code, lookup.row, lookup.askedAt, lookup.code])
            }
        }
    }
}

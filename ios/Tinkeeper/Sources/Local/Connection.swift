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

    /// What the server has decides how to go on.
    func begin(at server: URL, with home: Household) throws -> Beginning {
        let file = try openFile()
        if try home.hasAnyOf(commands: file.prepared()) {
            // The same household can have another address by now.
            try file.moveConnection(to: server)
            return .resumes
        }
        // Without any place in use, there is nothing here either.
        guard try home.isEmpty() || places(on: home).isEmpty else { return .occupied }
        // Nothing has arrived there, so everything can still be decided again.
        try file.startConnection(to: server)
        return .starts
    }

    func startConnection(to server: URL) throws { try openFile().startConnection(to: server) }

    /// Those that were not matched before.
    func placesToMatch(on server: Household) throws -> [PlaceToMatch] {
        let known = try openFile().connection()?.places ?? [:]
        return try places(on: server).filter { known[$0.id] == nil }
    }

    private func places(on server: Household) throws -> [PlaceToMatch] {
        let open = try household()
        return try read(open.home.placesToMatch(queue: open.file.commands(), server: server))
    }

    /// Of what is not prepared yet. Afterwards it is too late.
    func codesToLookUp() throws -> [String] {
        let open = try household(), new = try open.file.unprepared().commands
        return try new.isEmpty ? [] : open.home.codesToLookUp(queue: new)
    }

    /// Gives everything that was changed since the last time its final form, before any of it is sent. Returns all of
    /// it, or nil if a location was used meanwhile that is not matched.
    func prepare(for server: Household, places: [UUID: UUID]) throws -> [String]? {
        let open = try household()
        guard let connection = try open.file.connection() else { throw Self.notFound }
        let all = connection.places.merging(places) { old, _ in old }
        guard try self.places(on: server).allSatisfy({ all[$0.id] != nil }) else { return nil }
        let new = try open.file.unprepared(), done = try open.file.prepared()
        guard !new.commands.isEmpty else { return done }
        let prepared = try Self.asking {
            try open.home.prepare(queue: new.commands, done: done, server: server, places: all, now: time)
        }
        try open.file.save(
            prepared: identified(prepared.commands), until: new.until, places: all, hasHistory: prepared.hasHistory)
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

    /// The server has everything. From here on this household is not used any more, and can be deleted. False if
    /// something was changed that is not prepared.
    func finishConnection() throws -> Bool {
        guard try openFile().finishConnection(now: now()) else { return false }
        try close()
        return true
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
                hasHistory: row["has_history"], isFinished: finishedAt != nil)
        }
    }

    /// Forgets another one.
    func startConnection(to server: URL) throws {
        try write { db in
            try Self.removeConnection(db)
            try db.execute(
                sql: """
                    INSERT INTO connection (id, server, places, has_history, prepared_until)
                    VALUES (1, ?, '[]', 1, 0)
                    """,
                arguments: [server.absoluteString])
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

    func prepared() throws -> [String] {
        try read { try String.fetchAll($0, sql: "SELECT command FROM prepared ORDER BY position") }
    }

    /// The commands of the queue that are not prepared, and where they end.
    func unprepared() throws -> (commands: [String], until: Int64) {
        try read { db in
            let start = try Int64.fetchOne(db, sql: "SELECT prepared_until FROM connection") ?? 0
            let rows = try GRDB.Row.fetchAll(
                db, sql: "SELECT position, command FROM queue WHERE position > ? ORDER BY position", arguments: [start])
            return (rows.map { $0["command"] }, rows.last?["position"] ?? start)
        }
    }

    func save(
        prepared: [(id: UUID, text: String)], until: Int64, places: [UUID: UUID], hasHistory: Bool
    ) throws {
        try write { db in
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
            if all { try db.execute(sql: "DELETE FROM imported") }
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

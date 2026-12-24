import Foundation
import GRDB
import TinkeeperRules

nonisolated struct StorageError: LocalizedError, Equatable {
    let reason: String
    var errorDescription: String? { String(localized: .errorStorage(reason: reason)) }
}

/// The household in SQLite on this iPhone. Rows are kept as the JSON of the rules, which alone know what is in them.
///
/// Every change is also a command in `queue`, from the very first one on, so that a server can get all of them later.
nonisolated struct HouseholdFile: Sendable {
    /// What the database needs to know of a row.
    private struct Row: Decodable {
        struct Content: Decodable {
            let id: String?
            let code: String?
            let thing: String?
            let productId: String?
            let undoes: String?
            let madeAt: String?
            let change: Int64?
        }

        let table: String
        let row: Content
    }

    private let database: DatabaseQueue

    /// Part of the backup of the phone, as there may be no other copy.
    static let standard = URL.applicationSupportDirectory.appending(path: "household/household.sqlite")

    init(_ file: URL) throws {
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        database = try Self.explaining {
            let database = try DatabaseQueue(path: file.path)
            try Self.migrations.migrate(database)
            return database
        }
    }

    private static var migrations: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("household") { db in
            try db.execute(sql: """
                CREATE TABLE household (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    user_id TEXT NOT NULL,
                    change INTEGER NOT NULL
                );
                -- Everything except the history, which is not kept in memory.
                CREATE TABLE shown_rows (
                    kind TEXT NOT NULL,
                    id TEXT NOT NULL,
                    row TEXT NOT NULL,
                    PRIMARY KEY (kind, id)
                );
                CREATE TABLE shown_events (
                    id TEXT PRIMARY KEY NOT NULL,
                    product_id TEXT NOT NULL,
                    undoes TEXT,
                    made_at TEXT NOT NULL,
                    change INTEGER NOT NULL,
                    row TEXT NOT NULL
                );
                CREATE INDEX shown_events_order ON shown_events (made_at, change, id);
                CREATE INDEX shown_events_product ON shown_events (product_id, made_at, change, id);
                CREATE INDEX shown_events_undoes ON shown_events (undoes);
                -- Commands that no server has answered, in their order.
                CREATE TABLE queue (
                    position INTEGER PRIMARY KEY AUTOINCREMENT,
                    id TEXT NOT NULL UNIQUE,
                    command TEXT NOT NULL
                );
                """)
        }
        migrator.registerMigration("records") { db in
            // As Open Food Facts has them, so that a later version can read them in another way. Without a product, it
            // does not know the barcode.
            try db.execute(sql: """
                CREATE TABLE records (
                    code TEXT PRIMARY KEY NOT NULL,
                    product TEXT,
                    asked_at DATETIME NOT NULL
                )
                """)
        }
        return migrator
    }

    private static func explaining<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as DatabaseError {
            throw StorageError(reason: error.message ?? "\(error.resultCode)")
        }
    }

    private func read<T>(_ body: (Database) throws -> T) throws -> T {
        try Self.explaining { try database.read(body) }
    }

    private func write(_ body: (Database) throws -> Void) throws {
        try Self.explaining { try database.write(body) }
    }

    func close() throws { try Self.explaining { try database.close() } }

    // MARK: Reading

    struct Content {
        let userId: UUID
        let change: Int64
        let rows: [String]
        let records: [Record]
    }

    /// What Open Food Facts has said about a barcode.
    struct Record {
        let code: String
        let product: String?
        let askedAt: Date
    }

    /// Without the history. Nil if nobody has started yet.
    func load() throws -> Content? {
        try read { db in
            guard let household = try GRDB.Row.fetchOne(db, sql: "SELECT user_id, change FROM household"),
                  let userId = UUID(uuidString: household["user_id"]) else { return nil }
            return try Content(
                userId: userId, change: household["change"],
                rows: String.fetchAll(db, sql: "SELECT row FROM shown_rows"),
                records: GRDB.Row.fetchAll(db, sql: "SELECT * FROM records").map(Record.init))
        }
    }

    func record(_ code: String) throws -> Record? {
        try read { db in
            try GRDB.Row.fetchOne(db, sql: "SELECT * FROM records WHERE code = ?", arguments: [code]).map(Record.init)
        }
    }

    func command(_ id: UUID) throws -> String? {
        try read { db in
            try String.fetchOne(db, sql: "SELECT command FROM queue WHERE id = ?", arguments: [id.key])
        }
    }

    func commands() throws -> [String] {
        try read { try String.fetchAll($0, sql: "SELECT command FROM queue ORDER BY position") }
    }

    /// Newest first. Nil if there is no event `before`.
    func events(before: UUID?, limit: Int) throws -> [UUID]? {
        try read { db in
            let newest = "ORDER BY made_at DESC, change DESC, id DESC LIMIT ?"
            guard let before else {
                return try UUID.all(db, "SELECT id FROM shown_events \(newest)", [limit])
            }
            let place = "SELECT made_at, change, id FROM shown_events WHERE id = ?"
            guard try GRDB.Row.fetchOne(db, sql: place, arguments: [before.key]) != nil else { return nil }
            return try UUID.all(
                db, "SELECT id FROM shown_events WHERE (made_at, change, id) < (\(place)) \(newest)",
                [before.key, limit])
        }
    }

    func lastEvent(ofProducts ids: [UUID]) throws -> UUID? {
        try read { db in
            try UUID.all(
                db,
                """
                SELECT id FROM shown_events WHERE product_id IN (\(databaseQuestionMarks(count: ids.count)))
                ORDER BY made_at DESC, change DESC, id DESC LIMIT 1
                """,
                StatementArguments(ids.map(\.key))
            ).first
        }
    }

    /// The rows of these events, of those that they undo, and of those that undo them.
    func rows(ofEvents ids: [UUID]) throws -> [String] {
        try read { db in
            let these = databaseQuestionMarks(count: ids.count)
            let keys = StatementArguments(ids.map(\.key))
            return try String.fetchAll(
                db,
                sql: """
                    SELECT row FROM shown_events WHERE id IN (\(these)) OR undoes IN (\(these))
                        OR id IN (SELECT undoes FROM shown_events WHERE id IN (\(these)))
                    """,
                arguments: keys + keys + keys)
        }
    }

    // MARK: Writing

    func save(_ record: Record) throws {
        try write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO records (code, product, asked_at) VALUES (?, ?, ?)",
                arguments: [record.code, record.product, record.askedAt])
        }
    }

    /// Everything that came out of commands, or nothing. The first time also says who the user is.
    func save(
        _ rows: [String], of commands: [(id: UUID, text: String)], change: Int64, startingWith userId: UUID? = nil
    ) throws {
        try write { db in
            if let userId {
                try db.execute(
                    sql: "INSERT INTO household (id, user_id, change) VALUES (1, ?, 0)", arguments: [userId.key])
            }
            try db.execute(sql: "UPDATE household SET change = ?", arguments: [change])
            for row in rows { try Self.store(row, in: db) }
            for command in commands {
                try db.execute(
                    sql: "INSERT INTO queue (id, command) VALUES (?, ?)", arguments: [command.id.key, command.text])
            }
        }
    }

    private static func store(_ text: String, in db: Database) throws {
        let row = try JSONDecoder.tinkeeper.decode(Row.self, from: Data(text.utf8))
        let content = row.row
        switch row.table {
        case "event":
            try db.execute(
                sql: """
                    INSERT OR REPLACE INTO shown_events (id, product_id, undoes, made_at, change, row)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                arguments: [content.id, content.productId, content.undoes, content.madeAt, content.change, text])
            return
        case "gone":
            try db.execute(
                sql: "DELETE FROM shown_rows WHERE kind = ? AND id = ?", arguments: [content.thing, content.id])
        default: break
        }
        // Different things may have the same id, in theory.
        let id = [content.thing, content.id ?? content.code].compactMap(\.self).joined(separator: "/")
        try db.execute(
            sql: "INSERT OR REPLACE INTO shown_rows (kind, id, row) VALUES (?, ?, ?)", arguments: [row.table, id, text])
    }
}

private nonisolated extension HouseholdFile.Record {
    init(_ row: Row) {
        self.init(code: row["code"], product: row["product"], askedAt: row["asked_at"])
    }
}

private nonisolated extension UUID {
    /// As the rules write it.
    var key: String { uuidString.lowercased() }

    static func all(_ db: Database, _ sql: String, _ arguments: StatementArguments) throws -> [UUID] {
        try String.fetchAll(db, sql: sql, arguments: arguments).compactMap(UUID.init)
    }
}

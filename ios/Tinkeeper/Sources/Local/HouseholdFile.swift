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
///
/// What the pages show are the rows that the server has confirmed, and over them the phone's own (`is_own`): what came
/// out of the commands in the queue. Without a server, all are its own. New rows of the server wait in `incoming` until
/// all of them are there, as only then they fit together.
nonisolated struct HouseholdFile: Sendable {
    /// What the database needs to know of a row.
    private struct Row: Decodable {
        struct Change: Decodable {}

        struct Content: Decodable {
            let id: String?
            let code: String?
            let thing: String?
            let productId: String?
            let undoes: String?
            let madeAt: String?
            let change: Int64?
            /// Of an event. Without any it came too late to do something, and the history leaves it out.
            let changes: [Change]?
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
            var configuration = Configuration()
            // Somebody who signs in again can be faster than the last request of before.
            configuration.busyMode = .timeout(5)
            let database = try DatabaseQueue(path: file.path, configuration: configuration)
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
        migrator.registerMigration("server") { db in
            try db.execute(sql: """
                CREATE TABLE rows (
                    is_own INTEGER NOT NULL,
                    kind TEXT NOT NULL,
                    id TEXT NOT NULL,
                    row TEXT NOT NULL,
                    PRIMARY KEY (is_own, kind, id)
                );
                INSERT INTO rows SELECT 1, kind, id, row FROM shown_rows;
                DROP TABLE shown_rows;
                CREATE TABLE events (
                    id TEXT PRIMARY KEY NOT NULL,
                    is_own INTEGER NOT NULL,
                    product_id TEXT NOT NULL,
                    undoes TEXT,
                    made_at TEXT NOT NULL,
                    change INTEGER NOT NULL,
                    is_empty INTEGER NOT NULL,
                    row TEXT NOT NULL
                );
                INSERT INTO events SELECT id, 1, product_id, undoes, made_at, change, 0, row FROM shown_events;
                DROP TABLE shown_events;
                CREATE INDEX events_order ON events (made_at, change, id);
                CREATE INDEX events_product ON events (product_id, made_at, change, id);
                CREATE INDEX events_undoes ON events (undoes);
                CREATE INDEX events_change ON events (change);
                CREATE TABLE server (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    -- After the last row that came, also if it is still in `incoming`
                    position TEXT,
                    -- The number of the household that the confirmed rows are from
                    change INTEGER,
                    -- What is in `incoming` replaces all confirmed rows.
                    starts_over INTEGER NOT NULL,
                    device_id TEXT,
                    app_version TEXT NOT NULL,
                    synced_at DATETIME
                );
                CREATE TABLE incoming (
                    position INTEGER PRIMARY KEY AUTOINCREMENT,
                    row TEXT NOT NULL
                );
                -- Changes that did not work, until somebody has seen to them.
                CREATE TABLE refused (
                    position INTEGER PRIMARY KEY AUTOINCREMENT,
                    id TEXT NOT NULL UNIQUE,
                    change TEXT NOT NULL
                );
                -- What the server says about barcodes that are not in the household yet. Without a row, nobody could ask it.
                CREATE TABLE lookups (
                    code TEXT PRIMARY KEY NOT NULL,
                    row TEXT,
                    asked_at DATETIME NOT NULL
                );
                """)
        }
        migrator.registerMigration("connection") { db in
            // Without a server: to which one the household is just being connected.
            try db.execute(sql: """
                CREATE TABLE connection (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    server TEXT NOT NULL,
                    places TEXT NOT NULL,
                    has_history INTEGER NOT NULL,
                    -- The last command of the queue that is in `prepared`
                    prepared_until INTEGER NOT NULL,
                    -- Makes other ids for the commands, for a server that has refused all of them before.
                    renaming TEXT,
                    -- From then on the server has everything, and this file is not needed any more.
                    finished_at DATETIME
                );
                -- The commands as that server gets them. They never change.
                CREATE TABLE prepared (
                    position INTEGER PRIMARY KEY AUTOINCREMENT,
                    id TEXT NOT NULL UNIQUE,
                    command TEXT NOT NULL
                );
                -- In the file of the server: which of those have been in its queue
                CREATE TABLE imported (id TEXT PRIMARY KEY NOT NULL);
                -- What this phone has found out by itself, before it had a server. Kept until the server knows it too.
                ALTER TABLE lookups ADD COLUMN is_own INTEGER NOT NULL DEFAULT 0;
                """)
        }
        migrator.registerMigration("merging") { db in
            // A household that has something in it gets only what is there now. `adds_up` says whether the counts of
            // products that both know are added up. It is NULL for one that was empty.
            try db.execute(sql: """
                ALTER TABLE connection ADD COLUMN adds_up INTEGER;
                -- Products and parent products that were found to be the same
                ALTER TABLE connection ADD COLUMN matches TEXT NOT NULL DEFAULT '[]';
                -- 1: somebody has stopped it for good. 2: and signed in again since.
                ALTER TABLE connection ADD COLUMN stopped INTEGER NOT NULL DEFAULT 0;
                -- The ids of everything that was ever in `prepared`. They tell which events on a server came from here.
                CREATE TABLE prepared_ever (id TEXT PRIMARY KEY NOT NULL);
                INSERT INTO prepared_ever SELECT id FROM prepared;
                """)
        }
        migrator.registerMigration("import") { db in
            // False after importing a file: its history has no commands in `queue`, so connecting to a server sends
            // only what is there now.
            try db.execute(sql: "ALTER TABLE household ADD COLUMN has_history INTEGER NOT NULL DEFAULT 1")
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

    func read<T>(_ body: (Database) throws -> T) throws -> T {
        try Self.explaining { try database.read(body) }
    }

    func write(_ body: (Database) throws -> Void) throws {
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

    /// What is shown, without the history. Nil if nobody has started yet, or if the server has not sent everything.
    func load() throws -> Content? {
        try read { db in
            guard let household = try GRDB.Row.fetchOne(db, sql: "SELECT user_id, change FROM household"),
                  let userId = UUID(uuidString: household["user_id"]) else { return nil }
            return try Content(
                userId: userId, change: household["change"],
                // Later ones win, and what is known about a barcode comes before the products that have it.
                rows: Self.lookedUp(db) + String.fetchAll(db, sql: "SELECT row FROM rows ORDER BY is_own"),
                records: GRDB.Row.fetchAll(db, sql: "SELECT * FROM records").map(Record.init))
        }
    }

    private static func lookedUp(_ db: Database) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT row FROM lookups WHERE row IS NOT NULL")
    }

    /// The name of a user, for example. Nil if there is none. `isConfirmed` leaves out what only this phone has done.
    func row(_ kind: String, _ id: UUID, isConfirmed: Bool = false) throws -> String? {
        try read { db in
            try String.fetchOne(
                db, sql: "SELECT row FROM rows WHERE kind = ? AND id = ? AND NOT (is_own AND ?) ORDER BY is_own DESC",
                arguments: [kind, id.key, isConfirmed])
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

    func commands(limit: Int = -1) throws -> [String] {
        try read { try Self.commands($0, limit: limit) }
    }

    private static func commands(_ db: Database, limit: Int = -1) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT command FROM queue ORDER BY position LIMIT ?", arguments: [limit])
    }

    /// Newest first. Nil if there is no event `before`.
    func events(before: UUID?, limit: Int) throws -> [UUID]? {
        try read { db in
            let newest = "ORDER BY made_at DESC, change DESC, id DESC LIMIT ?"
            guard let before else {
                return try UUID.all(db, "SELECT id FROM events WHERE is_empty = 0 \(newest)", [limit])
            }
            let place = "SELECT made_at, change, id FROM events WHERE id = ?"
            guard try GRDB.Row.fetchOne(db, sql: place, arguments: [before.key]) != nil else { return nil }
            return try UUID.all(
                db, "SELECT id FROM events WHERE is_empty = 0 AND (made_at, change, id) < (\(place)) \(newest)",
                [before.key, limit])
        }
    }

    func lastEvent(ofProducts ids: [UUID]) throws -> UUID? {
        try read { db in
            try UUID.all(
                db,
                """
                SELECT id FROM events WHERE product_id IN (\(databaseQuestionMarks(count: ids.count))) AND is_empty = 0
                ORDER BY made_at DESC, change DESC, id DESC LIMIT 1
                """,
                StatementArguments(ids.map(\.key))
            ).first
        }
    }

    /// The rows of these events, of those that they undo, and of those that undo them.
    func rows(ofEvents ids: [UUID]) throws -> [String] {
        try read { try Self.rows($0, ofEvents: ids) }
    }

    private static func rows(_ db: Database, ofEvents ids: [UUID]) throws -> [String] {
        // SQLite takes a limited number of arguments.
        let keys = try String(decoding: JSONEncoder().encode(ids.map(\.key)), as: UTF8.self)
        return try String.fetchAll(
            db,
            sql: """
                WITH these AS (SELECT value FROM json_each(?))
                SELECT row FROM events WHERE id IN these OR undoes IN these
                    OR id IN (SELECT undoes FROM events WHERE id IN these)
                """,
            arguments: [keys])
    }

    /// The whole history
    func events() throws -> [String] {
        try read { try String.fetchAll($0, sql: "SELECT row FROM events") }
    }

    func hasHistory() throws -> Bool {
        try read { try Bool.fetchOne($0, sql: "SELECT has_history FROM household") ?? true }
    }

    /// Oldest first, in parts, also those that changed nothing.
    func allEvents(offset: Int, limit: Int) throws -> [String] {
        try read { db in
            try String.fetchAll(
                db, sql: "SELECT row FROM events ORDER BY made_at, change, id LIMIT ? OFFSET ?",
                arguments: [limit, offset])
        }
    }

    // MARK: Writing

    func save(_ record: Record) throws {
        try save([record])
    }

    func save(_ records: [Record]) throws {
        guard !records.isEmpty else { return }
        try write { db in
            for record in records {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO records (code, product, asked_at) VALUES (?, ?, ?)",
                    arguments: [record.code, record.product, record.askedAt])
            }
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
            for row in rows { try Self.store(row, isOwn: true, in: db) }
            for command in commands {
                try db.execute(
                    sql: "INSERT INTO queue (id, command) VALUES (?, ?)", arguments: [command.id.key, command.text])
            }
        }
    }

    /// Everything that came out of an imported file, or nothing.
    func saveImported(
        _ rows: [String], records: [Record] = [], change: Int64, clearsHistory: Bool
    ) throws {
        try write { db in
            for record in records {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO records (code, product, asked_at) VALUES (?, ?, ?)",
                    arguments: [record.code, record.product, record.askedAt])
            }
            for row in rows { try Self.store(row, isOwn: true, in: db) }
            if clearsHistory {
                try db.execute(sql: "UPDATE household SET change = ?, has_history = 0", arguments: [change])
                try db.execute(sql: "DELETE FROM connection")
                try db.execute(sql: "DELETE FROM prepared")
            } else {
                try db.execute(sql: "UPDATE household SET change = ?", arguments: [change])
            }
        }
    }

    private static func store(_ text: String, isOwn: Bool, in db: Database) throws {
        let row = try JSONDecoder.tinkeeper.decode(Row.self, from: Data(text.utf8))
        let content = row.row
        switch row.table {
        case "event":
            try db.execute(
                sql: """
                    INSERT OR REPLACE INTO events (id, is_own, product_id, undoes, made_at, change, is_empty, row)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    content.id, isOwn, content.productId, content.undoes, content.madeAt, content.change,
                    content.changes?.isEmpty == true, text,
                ])
            return
        case "gone":
            try db.execute(
                sql: "DELETE FROM rows WHERE is_own = ? AND kind = ? AND id = ?",
                arguments: [isOwn, content.thing, content.id])
        default: break
        }
        // Different things may have the same id, in theory.
        let id = [content.thing, content.id ?? content.code].compactMap(\.self).joined(separator: "/")
        try db.execute(
            sql: "INSERT OR REPLACE INTO rows (is_own, kind, id, row) VALUES (?, ?, ?, ?)",
            arguments: [isOwn, row.table, id, text])
    }

    // MARK: With a server

    struct Server {
        /// Nil to start from the beginning.
        let position: SyncPosition?
        /// The number of the household that the pages are from. Nil until everything has arrived once.
        let change: Int64?
        let syncedAt: Date?
    }

    /// Another version of the app may know rows and fields that the last one left out. So it gets everything again,
    /// and shows what it has until then.
    func startSyncing(appVersion: String) throws {
        try write { db in
            guard try String.fetchOne(db, sql: "SELECT app_version FROM server") != appVersion else { return }
            try db.execute(
                sql: """
                    INSERT INTO server (id, starts_over, app_version) VALUES (1, 1, ?)
                        ON CONFLICT DO UPDATE SET position = NULL, starts_over = 1, app_version = excluded.app_version
                    """,
                arguments: [appVersion])
            try db.execute(sql: "DELETE FROM incoming")
        }
    }

    func server() throws -> Server {
        try read { db in
            guard let row = try GRDB.Row.fetchOne(db, sql: "SELECT position, change, synced_at FROM server") else {
                return Server(position: nil, change: nil, syncedAt: nil)
            }
            let position: String? = row["position"]
            return try Server(
                position: position.map(SyncPosition.init), change: row["change"], syncedAt: row["synced_at"])
        }
    }

    /// Everything that an answer of the server leads to, or nothing. Once all rows have arrived and there is nothing
    /// left to send, `rebuild` makes what is shown out of them. Until then the pages stay as they are. Returns whether
    /// that happened.
    func takeOver(
        _ answer: SyncAnswer, refused: [RefusedChange], now: Date,
        rebuild: (Confirmed) throws -> (rows: [String], change: Int64)
    ) throws -> Bool {
        var isDone = false
        try write { db in
            if answer.startsOver, try String.fetchOne(db, sql: "SELECT position FROM server") != nil {
                // A backup may not know what was sent before.
                try db.execute(sql: "DELETE FROM imported WHERE id NOT IN (SELECT id FROM queue)")
            }
            for result in answer.results {
                try db.execute(sql: "DELETE FROM queue WHERE id = ?", arguments: [result.id.key])
                // With a backup, the server can think again.
                if result.refusal == nil {
                    try db.execute(sql: "DELETE FROM refused WHERE id = ?", arguments: [result.id.key])
                }
            }
            for change in refused {
                try db.execute(
                    sql: "INSERT OR IGNORE INTO refused (id, change) VALUES (?, ?)",
                    arguments: [change.id.key, Self.json(change)])
            }
            if answer.startsOver { try db.execute(sql: "DELETE FROM incoming") }
            for row in answer.rows { try db.execute(sql: "INSERT INTO incoming (row) VALUES (?)", arguments: [row]) }
            try db.execute(
                sql: "UPDATE server SET position = ?, device_id = ?, starts_over = starts_over OR ?",
                arguments: [answer.position.text, answer.deviceId.key, answer.startsOver])

            guard !answer.position.hasMore else { return }
            let commands = try Self.commands(db)
            guard commands.isEmpty || answer.results.isEmpty || answer.needsUpdate else { return }
            try confirm(answer, commands: commands, now: now, in: db, rebuild: rebuild)
            isDone = true
        }
        return isDone
    }

    /// What the server says, before the queue is run on it again.
    struct Confirmed {
        /// Of the household after these rows
        let change: Int64
        /// Those that are new, also of the history
        let news: [String]
        /// There may be others before `news`.
        let startsOver: Bool
        let commands: [String]
        let deviceId: UUID
        /// All of them, also those that are not new
        let rows: () throws -> [String]
        /// These events, and everything that happened after this number
        let events: (_ ids: [UUID], _ after: Int64) throws -> [String]
    }

    private func confirm(
        _ answer: SyncAnswer, commands: [String], now: Date, in db: Database,
        rebuild: (Confirmed) throws -> (rows: [String], change: Int64)
    ) throws {
        let startsOver = try Bool.fetchOne(db, sql: "SELECT starts_over FROM server") ?? true
        let news = try String.fetchAll(db, sql: "SELECT row FROM incoming ORDER BY position")
        try db.execute(sql: "DELETE FROM rows WHERE is_own OR ?", arguments: [startsOver])
        try db.execute(sql: "DELETE FROM events WHERE is_own OR ?", arguments: [startsOver])
        for row in news { try Self.store(row, isOwn: false, in: db) }
        try db.execute(sql: "DELETE FROM incoming")
        try db.execute(
            sql: "DELETE FROM lookups WHERE is_own AND code IN (SELECT id FROM rows WHERE NOT is_own AND kind = 'record')")

        let shown = try rebuild(Confirmed(
            change: answer.position.change, news: news, startsOver: startsOver, commands: commands,
            deviceId: answer.deviceId,
            rows: { try Self.lookedUp(db) + String.fetchAll(db, sql: "SELECT row FROM rows WHERE NOT is_own") },
            events: { ids, change in
                try Self.rows(db, ofEvents: ids)
                    + String.fetchAll(db, sql: "SELECT row FROM events WHERE change > ?", arguments: [change])
            }))
        for row in shown.rows { try Self.store(row, isOwn: true, in: db) }
        try db.execute(
            sql: """
                INSERT INTO household (id, user_id, change) VALUES (1, ?, ?)
                    ON CONFLICT DO UPDATE SET user_id = excluded.user_id, change = excluded.change
                """,
            arguments: [answer.userId.key, shown.change])
        try db.execute(
            sql: "UPDATE server SET change = ?, starts_over = 0, synced_at = ?", arguments: [answer.position.change, now])
    }

    func unsent() throws -> Int {
        try read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM queue") ?? 0 }
    }

    /// The oldest first.
    func refused() throws -> [RefusedChange] {
        try read { db in
            try String.fetchAll(db, sql: "SELECT change FROM refused ORDER BY position").map {
                try JSONDecoder.tinkeeper.decode(RefusedChange.self, from: Data($0.utf8))
            }
        }
    }

    func replace(refused change: RefusedChange) throws {
        try write {
            try $0.execute(
                sql: "UPDATE refused SET change = ? WHERE id = ?", arguments: [Self.json(change), change.id.key])
        }
    }

    func forget(refused ids: [UUID]) throws {
        let keys = try Self.json(ids.map(\.key))
        try write {
            try $0.execute(
                sql: "DELETE FROM refused WHERE id IN (SELECT value FROM json_each(?))", arguments: [keys])
        }
    }

    /// Without a row to ask for it later.
    func save(lookup row: String?, of code: String, now: Date) throws {
        try write { db in
            try db.execute(
                sql: """
                    INSERT INTO lookups (code, row, asked_at) VALUES (?, ?, ?)
                        ON CONFLICT DO UPDATE SET
                            row = COALESCE(excluded.row, row), asked_at = excluded.asked_at,
                            is_own = is_own AND excluded.row IS NULL
                    """,
                arguments: [code, row, now])
        }
    }

    /// Barcodes that were scanned without a connection.
    func missedLookups() throws -> [String] {
        try read { try String.fetchAll($0, sql: "SELECT code FROM lookups WHERE row IS NULL ORDER BY asked_at") }
    }

    /// What the server says about a barcode comes with the products that have it. The rest is not worth keeping.
    func forgetLookups(before date: Date) throws {
        try write { try $0.execute(sql: "DELETE FROM lookups WHERE asked_at < ? AND NOT is_own", arguments: [date]) }
    }

    static func json(_ value: some Encodable) throws -> String {
        try String(decoding: JSONEncoder.tinkeeper.encode(value), as: UTF8.self)
    }
}

nonisolated extension HouseholdFile.Record {
    init(_ row: Row) {
        self.init(code: row["code"], product: row["product"], askedAt: row["asked_at"])
    }
}

nonisolated extension UUID {
    /// As the rules write it.
    var key: String { uuidString.lowercased() }

    fileprivate static func all(_ db: Database, _ sql: String, _ arguments: StatementArguments) throws -> [UUID] {
        try String.fetchAll(db, sql: sql, arguments: arguments).compactMap(UUID.init)
    }
}

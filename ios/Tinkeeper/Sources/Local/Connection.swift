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
    /// For a household that has something in it already
    var merging: Merging?
    /// See `prepare` in `rules/src/connect.rs`.
    var renaming: UUID?
    /// Somebody has stopped it for good before, and signed in again.
    var wasStopped = false
    /// The server has everything. The household here is out of date from then on.
    var isFinished = false
}

/// See `rules/src/merge.rs`.
nonisolated struct Merging: Equatable {
    var food: Food
    /// Products and parent products that were found to be the same
    var matches: [UUID: UUID] = [:]
}

/// What only somebody who has seen both can know about products that are on this phone and on the server.
nonisolated enum Food {
    /// The household has counted it already.
    case same
    /// It adds up.
    case other
}

nonisolated enum Beginning {
    case starts
    /// Some of it is there already.
    case resumes
    /// There is something in it that did not come from here.
    case merges
}

/// What becomes of the household on the server.
nonisolated struct MergeOutcome: Decodable, Equatable {
    struct Product: Decodable, Equatable, Identifiable {
        enum Origin: String, Decodable {
            case new
            /// The household has it without this phone.
            case known
            /// It came from here before.
            case phone
        }

        let productId: UUID
        let name: String
        let brand: String?
        let origin: Origin
        /// How many are on this phone
        let here: Int
        /// How many are on the server, before and after
        let there: Int
        let after: Int
        /// How many are to come from this phone, and how many have
        let wanted: Int
        let arrived: Int
        /// Both have changed it since something of it arrived, so its count stays as it is there.
        let isUnclear: Bool

        var id: UUID { productId }
    }

    var products: [Product]
    /// Barcodes to sort out that are new there
    var inbox: Int
    /// All items in the household, before and after
    var total: Int
    var totalAfter: Int
}

/// Before anything is sent
nonisolated struct MergePreview: Equatable {
    let same: MergeOutcome
    let other: MergeOutcome

    /// Otherwise there is nothing to choose.
    var isQuestion: Bool { same != other }

    subscript(food: Food) -> MergeOutcome { food == .same ? same : other }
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
        /// Both have changed it, and nobody can say how many there are. Nil if the server had nothing before.
        var isUnclear: Bool?
        var id: UUID { productId }
    }

    var refused: [RefusedChange]
    var differences: [Difference]
}

nonisolated extension Shortfall {
    /// What is known before anything is sent.
    init(unclear outcome: MergeOutcome) {
        self.init(refused: [], differences: outcome.products.filter(\.isUnclear).compactMap(Difference.init))
    }
}

nonisolated extension Shortfall.Difference {
    /// Nil if there is none.
    init?(_ product: MergeOutcome.Product) {
        let isUnclear = product.isUnclear
        let (here, there) = isUnclear ? (product.here, product.there) : (product.wanted, product.arrived)
        guard here != there else { return nil }
        self.init(productId: product.id, name: product.name, here: here, there: there, isUnclear: isUnclear)
    }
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

    func hasHistory() throws -> Bool { try openFile().hasHistory() }

    /// What the server has decides how to go on. Needs its history. With `renames`, it has refused the commands before,
    /// and never forgets that.
    func begin(at server: URL, with home: Household, renames: Bool = false) throws -> Beginning {
        let open = try household(), file = open.file, before = try file.connection()
        if let before, try canResume(before, on: home) {
            // The same household can have another address by now.
            try file.moveConnection(to: server)
            return .resumes
        }
        // Without any place in use, there is nothing here either. What came from here before and was deleted there
        // cannot come again under the same ids.
        let isEmpty = try home.isEmpty() && !home.hasAnyOf(commands: file.commands())
        let hasNothingHere = try file.hasHistory() ? places(on: home).isEmpty : open.home.isEmpty()
        let starts = isEmpty || hasNothingHere
        // Nothing has arrived there, so everything can still be decided again.
        try file.startConnection(to: server, renaming: renames ? UUID() : before?.renaming)
        return starts ? .starts : .merges
    }

    private func canResume(_ connection: Connection, on home: Household) throws -> Bool {
        let open = try household(), prepared = try open.file.prepared()
        if connection.merging != nil {
            // Signing in can lead to another household.
            return !prepared.isEmpty && connection.places.values.contains { home.location(id: $0) != nil }
        }
        guard try open.file.hasHistory() else { return false }
        guard try home.hasAnyOf(commands: prepared) else { return false }
        // It can have gone on without this phone for a long time, so only what is there now can be compared.
        return try !connection.wasStopped || open.home.isOriginOf(server: home, own: open.file.preparedEver())
    }

    func hasArrived(on home: Household) throws -> Bool { try home.hasAnyOf(commands: openFile().prepared()) }

    /// Once somebody has signed in
    func startConnection(to server: URL) throws { try openFile().signedInAgain(to: server) }

    /// Those that were not matched before, or with one that is gone. What the server has answered (`settled`) needs
    /// none. For `merging`, neither does what is not used any more.
    func placesToMatch(
        on server: Household, settled: Set<UUID> = [], merging: Bool = false
    ) throws -> [PlaceToMatch] {
        let open = try household(), known = try open.file.connection()?.places ?? [:]
        let all: [PlaceToMatch] = try merging
            ? read(open.home.placesInUse(server: server)) : places(on: server, settled: settled)
        return all.filter { known[$0.id].flatMap(server.location) == nil }
    }

    private func places(on server: Household, settled: Set<UUID> = []) throws -> [PlaceToMatch] {
        let open = try household()
        return try read(open.home.placesToMatch(queue: open.file.commands(without: settled), server: server))
    }

    /// Of what is not prepared yet. Afterwards it is too late.
    func codesToLookUp() throws -> [String] {
        let open = try household(), new = try open.file.unprepared().commands
        if try isMerging() || !hasHistory() {
            guard try open.file.prepared().isEmpty || !new.isEmpty else { return [] }
            return open.home.codesInUse()
        }
        guard !new.isEmpty else { return [] }
        return try open.home.codesToLookUp(queue: new)
    }

    /// Gives everything that was changed since the last time its final form, before any of it is sent. Returns all of
    /// it, or nil if a location is needed meanwhile that is not matched.
    ///
    /// If a location was deleted on the server that something still needs, all of it gets a new form. What the server
    /// has answered (`settled`) is not sent again, so that does not matter.
    func prepare(
        for server: Household, places: [UUID: UUID], settled: Set<UUID> = [], isLast: Bool = false
    ) throws -> [String]? {
        let open = try household()
        guard let connection = try open.file.connection() else { throw Self.notFound }
        if let merging = connection.merging {
            return try prepare(merging, connection, for: server, places: places, settled: settled, isLast: isLast)
        }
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

    func identified(_ commands: [String]) throws -> [(id: UUID, text: String)] {
        struct Command: Decodable { let id: UUID }
        return try commands.map { text in
            let command: Command = try read(text)
            return (command.id, text)
        }
    }

    /// What Open Food Facts has said about products of this household.
    func ownLookups() throws -> [OwnLookup] {
        let open = try household()
        let codes = try Set(open.home.codesToLookUp(queue: open.file.commands())).union(open.home.codesInUse())
        return try open.file.records().filter { $0.product != nil && codes.contains($0.code) }.map {
            try OwnLookup(
                code: $0.code, row: openFoodFactsRow(code: $0.code, product: $0.product), askedAt: $0.askedAt)
        }
    }

    /// Only if the `server` has everything, or if somebody has `accepted` what is missing. It has answered everything,
    /// and `refused` some of it. `touched` are the products that others have changed the stock of.
    func finishConnection(
        with server: Household, touched: [UUID], refused: [RefusedChange], accepted: Shortfall? = nil,
        isLast: Bool = true
    ) throws -> Ending {
        let open = try household()
        guard try open.file.unprepared().commands.isEmpty else { return .changed }
        var shortfall = Shortfall(refused: refused, differences: [])
        if let connection = try open.file.connection(), let merging = connection.merging {
            guard let missing = try missing(merging, connection, on: server, refused: refused, isLast: isLast)
            else { return .changed }
            shortfall = missing
        } else {
            shortfall.differences = try read(open.home.differences(server: server, touched: touched))
        }
        shortfall.refused = try shortfall.refused.map { try named($0, in: open.home) }
        guard shortfall == Shortfall(refused: [], differences: []) || shortfall == accepted else {
            return .incomplete(shortfall)
        }
        guard try open.file.finishConnection(now: now()) else { return .changed }
        try close()
        return .finished
    }

    /// The server may not even have the product that this is about.
    func named(_ change: RefusedChange, in home: Household) throws -> RefusedChange {
        let here = try refusedChange(change.command, change.refusal, in: home)
        var named = change
        named.name = here.name ?? change.name
        named.otherName = here.otherName ?? change.otherName
        if named.barcodes.isEmpty { named.barcodes = here.barcodes }
        return named
    }

    func stopConnection() throws { try openFile().stopConnection() }
}

// MARK: The file of the server

extension LocalAPI {
    /// What the server has now, with what waits here to be sent, and with the history.
    func latest() async throws -> Household {
        try await sync()
        return try current()
    }

    /// What has come from this phone before is only in the history.
    func current() throws -> Household {
        let open = try household()
        return try open.home.adding(rows: open.file.events())
    }

    /// As it will be with these, for trying out what happens then.
    nonisolated static func adding(_ locations: [Location], to home: Household) throws -> Household {
        struct Line: Encodable {
            let table = "location"
            let row: Location
        }
        return try home.adding(rows: locations.map { try write(Line(row: $0)) })
    }

    /// Adds them to the household on the server at once. The same again changes nothing. Returns what it has then: one
    /// that somebody else has added with the same name takes the place of the one from here.
    func add(_ locations: [Location]) async throws -> Household {
        let commands = locations.map {
            Command(
                id: UUID(), madeAt: now(), content: CommandContent(type: .createLocation, locationId: $0.id, name: $0.name))
        }
        _ = try openFile().take(commands.map { try ($0.id, Self.write($0)) })
        try await sync()
        let refused = try openFile().refused().filter { change in commands.contains { $0.id == change.id } }
        if let first = refused.first {
            // Not one of those that are missing in the end
            try forget(refused)
            throw APIError.rejected(code: first.refusal.code, message: first.refusal.message)
        }
        return try current()
    }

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

    func forgetRefusedOfPhone(except left: [RefusedChange]) throws {
        let ids = Set(left.map(\.id))
        try forget(refusedOfPhone().filter { !ids.contains($0.id) })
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
            guard row["stopped"] != 1 else { return nil }
            func ids(_ column: String) throws -> [UUID: UUID] {
                let text: String = row[column]
                return try JSONDecoder.tinkeeper.decode([UUID: UUID].self, from: Data(text.utf8))
            }
            let addsUp: Bool? = row["adds_up"], finishedAt: Date? = row["finished_at"]
            return try Connection(
                server: server, places: ids("places"), hasHistory: row["has_history"],
                merging: addsUp.map { try Merging(food: $0 ? .other : .same, matches: ids("matches")) },
                renaming: (row["renaming"] as String?).flatMap(UUID.init), wasStopped: row["stopped"] == 2,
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
        try write {
            try $0.execute(sql: "UPDATE connection SET server = ?, stopped = 0", arguments: [server.absoluteString])
        }
    }

    /// If it was stopped before, it depends on the server whether that can go on.
    func signedInAgain(to server: URL) throws {
        var isThere = false
        try write { db in
            try db.execute(
                sql: "UPDATE connection SET server = ?, stopped = 2 WHERE stopped = 1", arguments: [server.absoluteString])
            isThere = db.changesCount == 1
        }
        if !isThere { try startConnection(to: server) }
    }

    /// What was prepared with the history can only go on as it is. All else is made anew.
    func stopConnection() throws {
        try write { db in
            try db.execute(sql: """
                UPDATE connection SET stopped = 1 WHERE adds_up IS NULL AND EXISTS (SELECT 1 FROM prepared)
                """)
            if db.changesCount == 0 { try Self.removeConnection(db) }
        }
    }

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
        prepared: [(id: UUID, text: String)], until: Int64, places: [UUID: UUID], matches: [UUID: UUID] = [:],
        hasHistory: Bool, startingOver: Bool = false
    ) throws {
        try write { db in
            if startingOver { try db.execute(sql: "DELETE FROM prepared") }
            for command in prepared {
                try db.execute(
                    sql: "INSERT INTO prepared (id, command) VALUES (?, ?)", arguments: [command.id.key, command.text])
                try db.execute(
                    sql: "INSERT OR IGNORE INTO prepared_ever (id) VALUES (?)", arguments: [command.id.key])
            }
            try db.execute(
                sql: """
                    UPDATE connection
                    SET places = ?, matches = ?, prepared_until = ?, has_history = has_history AND ?
                    """,
                arguments: [Self.json(places), Self.json(matches), until, hasHistory])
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

import Foundation
import GRDB
import TinkeeperRules

/// Taking a household to a server that has something in it already: only what is there now, see "Merging into a
/// household with stock" in `docs/plans/local-mode.md`.
///
/// What is missing is found out again each time, from what is on both sides and from what has come from this phone
/// before. So it does not matter where it was interrupted, or what was changed here meanwhile.
extension LocalAPI {
    func isMerging() throws -> Bool { try openFile().connection()?.merging != nil }

    /// What each answer leads to. Nothing is stored.
    func preview(on server: Household, places: [UUID: UUID]) throws -> MergePreview {
        func outcome(_ food: Food) throws -> MergeOutcome {
            try read(merge(into: server, places: places, Merging(food: food), updates: true).outcome)
        }
        return try MergePreview(same: outcome(.same), other: outcome(.other))
    }

    /// With the answer, which can be another one until something is prepared.
    func startMerging(_ food: Food, places: [UUID: UUID]) throws {
        try openFile().startMerging(food, places: places)
    }

    private func merge(
        into server: Household, places: [UUID: UUID], _ merging: Merging, updates: Bool
    ) throws -> Merged {
        let open = try household()
        return try open.home.merge(server: server, request: MergeRequest(
            places: places, matches: merging.matches, addsUp: merging.food == .other, own: open.file.preparedEver(),
            updates: updates, seed: UUID(), now: time))
    }

    /// All commands so far, and those for what is missing. Nil if a location is needed that is not matched. The `last`
    /// time only what was changed here since.
    func prepare(
        _ merging: Merging, _ connection: Connection, for server: Household, places: [UUID: UUID],
        settled: Set<UUID>, isLast: Bool
    ) throws -> [String]? {
        let file = try household().file, done = try file.prepared()
        // Until the server has answered them, nobody knows what has arrived.
        guard try identified(done).allSatisfy({ settled.contains($0.id) }) else { return done }
        var all = connection.places
        for place in try placesToMatch(on: server, merging: true) {
            guard let there = places[place.id], server.location(id: there) != nil else { return nil }
            all[place.id] = there
        }
        let new = try file.unprepared()
        if isLast, new.commands.isEmpty { return done }
        let merged = try merge(
            into: server, places: all, merging, updates: done.isEmpty || !new.commands.isEmpty)
        try file.save(
            prepared: identified(merged.commands), until: new.until, places: all, matches: merged.matches,
            hasHistory: false)
        return done + merged.commands
    }

    /// What was to arrive and did not, once everything is answered. Nil if it makes sense to try again: somebody else
    /// can have been faster.
    func missing(
        _ merging: Merging, _ connection: Connection, on server: Household, refused: [RefusedChange], isLast: Bool
    ) throws -> Shortfall? {
        guard try isLast || placesToMatch(on: server, merging: true).isEmpty else { return nil }
        let merged = try merge(into: server, places: connection.places, merging, updates: false)
        guard isLast || merged.commands.isEmpty else { return nil }
        let outcome: MergeOutcome = try read(merged.outcome)
        return Shortfall(
            // If nothing is missing, another command has done it later.
            refused: refused.filter { !merged.commands.isEmpty || !$0.isMadeGood },
            differences: outcome.products.compactMap(Shortfall.Difference.init))
    }
}

nonisolated extension RefusedChange {
    /// Whether comparing what is there finds out that this is missing.
    fileprivate var isMadeGood: Bool {
        switch command.content.type {
        case .add, .correct, .createParent, .createProduct, .addToInbox, .discardInbox: true
        default: false
        }
    }
}

nonisolated extension HouseholdFile {
    func startMerging(_ food: Food, places: [UUID: UUID]) throws {
        try write { db in
            try db.execute(
                sql: "UPDATE connection SET adds_up = ?, places = ?, has_history = 0",
                arguments: [food == .other, Self.json(places)])
        }
    }

    /// The ids of all commands that were ever made for a server
    func preparedEver() throws -> [UUID] {
        try read { try String.fetchAll($0, sql: "SELECT id FROM prepared_ever").compactMap(UUID.init) }
    }
}

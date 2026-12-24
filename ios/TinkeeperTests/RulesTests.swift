import Foundation
import Testing
@testable import Tinkeeper
import TinkeeperRules

/// That the rules work from Swift, and that the app understands what comes out. What they decide is tested in `rules/`.
struct RulesTests {
    private let user = UUID()
    private let pantry = UUID()

    private func command(_ content: [String: Any], id: UUID = UUID()) throws -> String {
        try text(["id": id.uuidString, "made_at": "2026-12-24T10:00:00Z", "content": content])
    }

    private func text(_ json: Any) throws -> String {
        try String(decoding: JSONSerialization.data(withJSONObject: json), as: UTF8.self)
    }

    private func read<T: Decodable>(_: T.Type, _ text: String?) throws -> T {
        try JSONDecoder.tinkeeper.decode(T.self, from: Data(#require(text).utf8))
    }

    private func home() throws -> Household {
        let rows: [[String: Any]] = [
            ["table": "user", "row": ["id": user.uuidString, "name": "Demo"]],
            ["table": "location", "row": ["id": pantry.uuidString, "name": "Pantry"]],
        ]
        return try Household(rows: rows.map(text), change: 7)
    }

    /// Phones can keep commands for years, so every example has to be understood forever.
    @Test func understandsEveryCommand() throws {
        final class Here {}
        let file = try #require(Bundle(for: Here.self).url(forResource: "commands", withExtension: "json"))
        let examples = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        #expect(examples.count > 20)
        for example in examples {
            do {
                _ = try home().apply(commands: [text(example)], known: [], userId: user, now: "2026-12-24T10:00:00Z")
            } catch RulesError.Refused {
                // Understood, but there is nothing in this household.
            }
        }
    }

    @Test func putsIn() throws {
        let (parent, product, event) = (UUID(), UUID(), UUID())
        let before = try home()
        let commands = try [
            command([
                "type": "create_parent", "parent_id": parent.uuidString, "name": "Äpfel",
                "default_location_id": pantry.uuidString,
                "asks_for_expiry": true, "asks_for_weight": false,
            ]),
            command(["type": "create_product", "product_id": product.uuidString, "parent_id": parent.uuidString]),
            command(
                [
                    "type": "add", "product_id": product.uuidString, "location_id": pantry.uuidString,
                    "expires_on": "2027-05-01", "count": 2,
                ],
                id: event
            ),
        ]
        let applied = try before.apply(commands: commands, known: [], userId: user, now: "2026-12-24T10:00:00Z")
        let after = applied.household

        #expect(applied.repeated == [false, false, false])
        #expect((before.change(), after.change()) == (7, 8))
        #expect(try read(Stock.self, before.stock(today: "2026-12-24")).parents.isEmpty)
        #expect(try read(Stock.self, after.stock(today: "2026-12-24")).parents.map(\.name) == ["Äpfel"])
        #expect(try read(ParentDetail.self, after.parent(id: parent)).parent.count == 2)
        #expect(try read(ProductList.self, after.products()).parents.count == 1)
        #expect(try read([ParentSummary].self, after.parents(query: "apf")).map(\.id) == [parent])
        #expect(try read(EventResult.self, after.eventResult(id: event, replayed: false)).event.id == event)

        // The rows that came out are all that has to be stored.
        let loaded = try before.adding(rows: applied.rows)
        #expect(loaded.products() == after.products())
        #expect(loaded.event(id: event) == after.event(id: event))
    }

    @Test func refuses() throws {
        let missing = try command(["type": "delete_product", "product_id": UUID().uuidString])
        let location = try command(["type": "create_location", "location_id": UUID().uuidString, "name": "pantry"])
        let error = try #require(throws: RulesError.self) {
            try home().apply(commands: [missing, location], known: [], userId: user, now: "2026-12-24T10:00:00Z")
        }
        guard case let .Refused(index, code, _) = error else { throw error }
        #expect((index, code) == (0, "not_found"))
    }

    @Test func saysWhatItDoesNotUnderstand() throws {
        let error = try #require(throws: RulesError.self) {
            try home().apply(
                commands: [command(["type": "freeze"])], known: [], userId: user, now: "2026-12-24T10:00:00Z"
            )
        }
        guard case let .NotUnderstood(explanation) = error else { throw error }
        #expect(explanation.contains("freeze"))
    }
}

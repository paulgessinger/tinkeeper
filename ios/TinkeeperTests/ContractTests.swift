import Foundation
import Testing
@testable import Tinkeeper
import TinkeeperRules

/// The examples are checked against the server's models too, so both sides agree on them.
@Suite struct ContractTests {
    @Test func responses() throws {
        try roundTrip("stock", Stock.self)
        try roundTrip("parent", ParentDetail.self)
        try roundTrip("products", ProductList.self)
        try roundTrip("history", History.self)
        try roundTrip("inbox", [InboxItem].self)
        try roundTrip("lookup-known", BarcodeLookup.self)
        try roundTrip("lookup-found", BarcodeLookup.self)
        try roundTrip("lookup-not-found", BarcodeLookup.self)
        try roundTrip("event-result", EventResult.self)
        try roundTrip("session", Session.self)
        try roundTrip("error", ErrorResponse.self)
    }

    @Test func syncing() throws {
        let data = try JSONSerialization.data(withJSONObject: example("sync"))
        let answer = try SyncAnswer(data)
        #expect(answer.results.map(\.refusal?.code) == [nil, "not_enough_stock"])
        #expect(answer.rows.count > 5)
        #expect((answer.position.change, answer.position.hasMore, answer.startsOver, answer.needsUpdate) == (815, false, false, false))
        // The rules understand every row.
        _ = try Household(rows: answer.rows, change: answer.position.change)

        let request = try #require(try example("request-sync") as? [String: Any])
        let commands = try #require(request["commands"] as? [[String: Any]]).map {
            try String(decoding: JSONSerialization.data(withJSONObject: $0), as: UTF8.self)
        }
        let position = try SyncPosition(
            String(decoding: JSONSerialization.data(withJSONObject: #require(request["position"])), as: UTF8.self))
        let ours = try JSONSerialization.jsonObject(with: SyncAnswer.request(position: position, commands: commands))
        #expect(normalised(ours) == normalised(request))
    }

    @Test func requests() throws {
        try roundTrip("request-product", ProductCreate.self)
        try roundTrip("request-product-update", ProductUpdate.self)
        try roundTrip("request-parent-update", ParentUpdate.self)
        try roundTrip("request-merge", ParentMerge.self)

        let add = try fields("request-add"), use = try fields("request-use")
        let correct = try fields("request-correct"), undo = try fields("request-undo")
        try expect(
            EventRequest.add(
                id: id(add["id"]), productId: id(add["product_id"]), locationId: id(add["location_id"]),
                expiresOn: nil, count: 1), encodesAs: "request-add")
        // The examples have no weight here, and nulls are left out when comparing.
        let weighed = EventRequest.add(
            id: UUID(), productId: UUID(), locationId: UUID(), expiresOn: nil, weight: 500, count: 1)
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder.tinkeeper.encode(weighed)) as? [String: Any]
        #expect(sent?["weight"] as? Int == 500)
        try expect(EventRequest.use(id: id(use["id"]), lotId: id(use["lot_id"]), count: 1), encodesAs: "request-use")
        try expect(
            EventRequest.correct(id: id(correct["id"]), lotId: id(correct["lot_id"]), delta: -1),
            encodesAs: "request-correct")
        let move = try fields("request-move")
        try expect(
            EventRequest.move(
                id: id(move["id"]), lotId: id(move["lot_id"]), locationId: id(move["location_id"]), count: 2),
            encodesAs: "request-move")
        let expiry = try fields("request-set-expiry")
        try expect(
            EventRequest.setExpiry(
                id: id(expiry["id"]), lotId: id(expiry["lot_id"]), expiresOn: LocalDate("2027-12-01"), count: 2),
            encodesAs: "request-set-expiry")
        let weight = try fields("request-set-weight")
        try expect(
            EventRequest.setWeight(id: id(weight["id"]), lotId: id(weight["lot_id"]), weight: 380, count: 2),
            encodesAs: "request-set-weight")
        let part = try fields("request-use-part"), left = try fields("request-set-left")
        try expect(
            EventRequest.use(
                id: id(part["id"]), lotId: id(part["lot_id"]), count: 1, amount: Part(value: 1, unit: .pieces)),
            encodesAs: "request-use-part")
        try expect(
            EventRequest.setLeft(
                id: id(left["id"]), lotId: id(left["lot_id"]), left: Part(value: 4, unit: .pieces), count: 1),
            encodesAs: "request-set-left")
        try expect(
            EventRequest.undo(id: id(undo["id"]), eventId: id(undo["event_id"])), encodesAs: "request-undo")
    }

    /// Decoding ignores unknown fields, so encode again to notice any the app has missed.
    private func roundTrip<T: Codable>(_ name: String, _ type: T.Type) throws {
        try expect(ExampleAPI.load(name, as: type), encodesAs: name)
    }

    private func expect(_ value: some Encodable, encodesAs name: String) throws {
        let ours = try JSONSerialization.jsonObject(with: JSONEncoder.tinkeeper.encode(value))
        #expect(normalised(ours) == normalised(try example(name)), "\(name)")
    }

    /// Without nulls, which Swift leaves out, and with ids in one case.
    private func normalised(_ value: Any) -> NSObject {
        switch value {
        case let object as [String: Any]:
            object.filter { !($0.value is NSNull) }.mapValues(normalised) as NSDictionary
        case let array as [Any]: array.map(normalised) as NSArray
        case let text as String: (UUID(uuidString: text)?.uuidString ?? text) as NSString
        default: value as! NSObject
        }
    }

    private func example(_ name: String) throws -> Any {
        let url = try #require(Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "examples"))
        return try JSONSerialization.jsonObject(with: Data(contentsOf: url))
    }

    private func fields(_ name: String) throws -> [String: Any] {
        try #require(try example(name) as? [String: Any])
    }

    private func id(_ value: Any?) throws -> UUID {
        try #require((value as? String).flatMap { UUID(uuidString: $0) })
    }
}

@Suite struct LocalDateTests {
    @Test func text() {
        #expect(LocalDate("2026-12-24")?.description == "2026-12-24")
        #expect(LocalDate("2026-02-30") == nil)
        #expect(LocalDate("24.12.2026") == nil)
    }

    @Test func order() throws {
        #expect(try #require(LocalDate("2026-12-31")) < #require(LocalDate("2027-01-01")))
    }

    @Test func staysTheSameDay() throws {
        let day = try #require(LocalDate("2026-12-24"))
        #expect(LocalDate(day.date) == day)
    }
}

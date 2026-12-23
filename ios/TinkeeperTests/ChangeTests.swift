import Foundation
import Testing
@testable import Tinkeeper

/// Answers `POST /events` with the given results in turn and remembers what was sent.
private actor FakeServer: HTTPTransport {
    enum Answer { case accepted, offline, rejected(String) }

    private var answers: [Answer]
    private(set) var sent: [Data] = []

    init(_ answers: Answer...) { self.answers = answers }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        sent.append(request.httpBody ?? Data())
        func respond(_ status: Int, _ data: Data) -> (Data, URLResponse) {
            (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        switch answers.removeFirst() {
        case .offline: throw URLError(.notConnectedToInternet)
        case .accepted:
            let url = Bundle.main.url(forResource: "event-result", withExtension: "json", subdirectory: "examples")!
            return try respond(200, Data(contentsOf: url))
        case let .rejected(code):
            return respond(409, Data(#"{"error": {"code": "\#(code)", "message": "No"}}"#.utf8))
        }
    }

    var sentIds: [String] {
        sent.compactMap { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["id"] as? String }
    }
}

@MainActor @Suite struct StockChangesTests {
    private func setUp(_ server: FakeServer) -> (AppModel, StockChanges) {
        let api = ServerAPI(server: URL(string: "https://example.org")!, token: "t", transport: server)
        let model = AppModel(api: api)
        return (model, StockChanges(api: api, model: model))
    }

    private let use = EventRequest.use(id: UUID(), lotId: UUID(), count: 1)

    @Test func confirmsWithUndo() async {
        let (model, changes) = setUp(FakeServer(.accepted))
        #expect(await changes.send(use) == .done)
        #expect(changes.confirmation?.text == "Put in 1 Monini Classico")
        #expect(changes.confirmation?.undoes != nil)
        #expect(model.stockRevision == 1)
    }

    @Test func tryingAgainKeepsTheId() async throws {
        let server = FakeServer(.offline, .accepted)
        let (model, changes) = setUp(server)
        changes.perform(use)
        try await until { changes.problem != nil }
        let request = try #require(changes.problem?.request)
        #expect(model.stockRevision == 0)
        changes.problem = nil
        changes.perform(request)
        try await until { changes.confirmation != nil }
        #expect(await server.sentIds == [use.id.uuidString, use.id.uuidString])
    }

    @Test func notEnoughStockLoadsAgain() async {
        let (model, changes) = setUp(FakeServer(.rejected("not_enough_stock")))
        #expect(await changes.send(use) == .refused("There are not that many left."))
        #expect(changes.confirmation == nil)
        #expect(model.stockRevision == 1)
    }

    @Test func endedSessionReturnsToSignIn() async {
        let (model, changes) = setUp(FakeServer(.rejected("not_signed_in")))
        #expect(await changes.send(use) == .ignored)
        #expect(model.api == nil)
        #expect(model.signInNotice != nil)
    }

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }
}

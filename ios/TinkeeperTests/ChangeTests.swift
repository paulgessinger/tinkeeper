import Foundation
import Testing
@testable import Tinkeeper

@MainActor @Suite struct StockChangesTests {
    private let api = FakeAPI()
    private let model: AppModel
    private let changes: StockChanges
    private let use: EventRequest

    init() throws {
        model = AppModel(api: api)
        changes = StockChanges(api: api, model: model)
        let oil = api.addProduct("Oil", code: "1", lots: [(api.pantry, nil, 2)])
        use = .use(id: UUID(), lotId: try #require(api.stockLots(of: oil).first).id, count: 1)
    }

    @Test func confirmsWithUndo() async {
        #expect(await changes.send(use) == .done)
        #expect(changes.confirmation?.text == "Put in 1 Oil")
        #expect(changes.confirmation?.undoes == use.id)
        #expect(model.stockRevision == 1)
    }

    /// As for the line of a receipt, which only the server can put in.
    @Test func tryingAgainKeepsTheId() async throws {
        api.failures[.send] = [.answerLost]
        changes.perform(use)
        try await until { changes.problem != nil }
        let request = try #require(changes.problem?.request)
        #expect(model.stockRevision == 0)
        changes.problem = nil
        changes.perform(request)
        try await until { changes.confirmation != nil }
        #expect(api.sent.map(\.id) == [use.id, use.id])
        #expect(api.stockLots(of: api.productsById.values.first!).map(\.count) == [1])
    }

    @Test func notEnoughStockLoadsAgain() async {
        api.failures[.send] = [.rejected("not_enough_stock")]
        #expect(await changes.send(use) == .refused("There are not that many left."))
        #expect(changes.confirmation == nil)
        #expect(model.stockRevision == 1)
    }

    @Test func endedSessionReturnsToSignIn() async {
        api.failures[.send] = [.signedOut]
        #expect(await changes.send(use) == .ignored)
        #expect(model.api == nil)
        #expect(model.signInNotice != nil)
    }

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }
}

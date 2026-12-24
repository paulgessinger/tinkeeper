import Observation
import SwiftUI

/// How a page reads and writes its part of the ``OfflineCopy``.
nonisolated struct SavedPage<Value: Codable & Sendable>: Sendable {
    let read: @Sendable (OfflineCopy) async -> Saved<Value>?
    let write: @Sendable (OfflineCopy, Value) async -> Void
    /// The server says that there is no such page any more.
    var remove: @Sendable (OfflineCopy) async -> Void = { _ in }
}

nonisolated extension SavedPage where Value == Stock {
    static var stock: Self { .init { await $0.stock } write: { await $0.save($1) } }
}

nonisolated extension SavedPage where Value == User {
    static var user: Self { .init { await $0.user } write: { await $0.save($1) } }
}

nonisolated extension SavedPage where Value == ParentDetail {
    static func parent(_ id: UUID) -> Self {
        .init { await $0.parent(id) } write: { await $0.save($1) } remove: { await $0.remove(parents: [id]) }
    }
}

nonisolated extension SavedPage where Value == [ParentSummary] {
    /// The copy has all of them anyway.
    static func search(_ query: String) -> Self { .init { await $0.parents(matching: query) } write: { _, _ in } }
}

nonisolated extension SavedPage where Value == ProductList {
    /// Made of the pages of all parent products, which are saved anyway.
    static var products: Self { .init { await $0.products } write: { _, _ in } }
}

/// What to say above a page that does not show the current state.
nonisolated enum PageNotice: Equatable {
    case problem(String)
    case old(Date, isOffline: Bool)
}

/// What a page shows from the server. A failed refresh keeps what was there. Without an answer, it shows
/// what was saved on the phone.
@Observable
final class PageLoader<Value: Codable & Sendable> {
    private(set) var value: Value?
    private(set) var problem: String?
    /// When `value` was loaded from the server.
    private var date: Date?
    private var isOffline = false
    /// `value` was saved earlier, and the server has not answered yet.
    private var isStandingIn = false
    @ObservationIgnored private var latest = 0
    @ObservationIgnored private let patience: Duration

    /// `patience` is how long to wait for the server before showing what was saved.
    init(patience: Duration = .milliseconds(500)) {
        self.patience = patience
    }

    var notice: PageNotice? {
        guard value != nil else { return nil }
        if let problem {
            if isOffline, let date { return .old(date, isOffline: true) }
            return .problem(problem)
        }
        return isStandingIn ? date.map { .old($0, isOffline: false) } : nil
    }

    func load(_ model: AppModel, _ page: SavedPage<Value>, _ fetch: @escaping () async throws -> Value) async {
        latest += 1
        let current = latest
        let copy = model.local?.copy
        // Pull to refresh cancels its task as soon as the page redraws, which must not stop this.
        await Task {
            let standIn = Task {
                try await Task.sleep(for: patience)
                await showSaved(page, from: copy, for: current)
            }
            defer { standIn.cancel() }
            do {
                let new = try await fetch()
                model.reachedServer()
                guard current == latest else { return }
                // What is already shown changes smoothly.
                withAnimation(value == nil || UIAccessibility.isReduceMotionEnabled ? nil : .snappy(duration: 0.3)) {
                    value = new
                    date = .now
                    problem = nil
                    isStandingIn = false
                }
                if let copy { await page.write(copy, new) }
            } catch {
                let message = model.report(error)
                if case .rejected(code: "not_found", _)? = error as? APIError {
                    if let copy { await page.remove(copy) }
                    guard current == latest else { return }
                    // Nothing of it is true any more, also not what is being read from the copy.
                    latest += 1
                    (value, date, isStandingIn, isOffline, problem) = (nil, nil, false, false, message)
                    return
                }
                await showSaved(page, from: copy, for: current)
                guard current == latest else { return }
                problem = message
                isOffline = (error as? APIError)?.isUnreachable == true
            }
        }.value
    }

    private func showSaved(_ page: SavedPage<Value>, from copy: OfflineCopy?, for load: Int) async {
        guard value == nil, let copy, let saved = await page.read(copy) else { return }
        guard value == nil, load == latest else { return }
        value = saved.value
        date = saved.date
        isStandingIn = true
    }
}

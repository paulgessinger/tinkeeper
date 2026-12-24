import Observation
import SwiftUI

/// What to say above a page that does not show the current state, and how many changes the server does not have.
nonisolated enum PageNotice: Equatable {
    case problem(String, unsent: Int = 0)
    case old(Date, isOffline: Bool, unsent: Int = 0)
}

/// What a page shows. If loading it again fails, it keeps what was there.
@Observable
final class PageLoader<Value: Sendable> {
    private(set) var value: Value?
    private(set) var problem: String?
    @ObservationIgnored private var latest = 0

    var notice: PageNotice? { value == nil ? nil : problem.map { .problem($0) } }

    func load(_ model: AppModel, _ fetch: @escaping () async throws -> Value) async {
        latest += 1
        let current = latest
        // Pull to refresh cancels its task as soon as the page redraws, which must not stop this.
        await Task {
            do {
                let new = try await fetch()
                guard current == latest else { return }
                // What is already shown changes smoothly.
                withAnimation(value == nil || UIAccessibility.isReduceMotionEnabled ? nil : .snappy(duration: 0.3)) {
                    value = new
                    problem = nil
                }
            } catch {
                let message = model.report(error)
                guard current == latest else { return }
                // Nothing of it is true any more.
                if case .rejected(code: "not_found", _)? = error as? APIError { value = nil }
                problem = message
            }
        }.value
    }
}

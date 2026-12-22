import Observation
import SwiftUI

/// What a page shows from the server. A failed refresh keeps what was there.
@Observable
final class PageLoader<Value> {
    private(set) var value: Value?
    private(set) var problem: String?
    @ObservationIgnored private var latest = 0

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
                }
                problem = nil
            } catch {
                guard current == latest else { return }
                problem = model.report(error)
            }
        }.value
    }
}

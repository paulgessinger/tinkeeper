import SwiftUI

extension View {
    /// Shows the spinner for a moment even if the answer is there at once. It would disappear under the finger.
    func pullToRefresh(_ action: @escaping () async -> Void) -> some View {
        refreshable {
            // A task of its own, because redrawing the page with the answer cancels the one of the refresh.
            let shortest = Task { try? await Task.sleep(for: .seconds(1)) }
            await action()
            await shortest.value
        }
    }
}

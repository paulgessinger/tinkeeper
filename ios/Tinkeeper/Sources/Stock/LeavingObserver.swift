import SwiftUI

extension View {
    /// Says when going back from this page begins (`true`), also with a swipe, and when it is given up (`false`).
    /// A navigation path only changes once the finger has lifted.
    func onLeaving(_ action: @escaping (Bool) -> Void) -> some View {
        background { LeavingObserver(action: action).accessibilityHidden(true) }
    }
}

private struct LeavingObserver: UIViewControllerRepresentable {
    let action: (Bool) -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) { controller.action = action }

    final class Controller: UIViewController {
        var action: (Bool) -> Void = { _ in }

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            action(false)
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            action(true)
            // Without this a swipe that is given up would only count once the page is back in place.
            transitionCoordinator?.notifyWhenInteractionChanges { [weak self] context in
                let isCancelled = context.isCancelled
                MainActor.assumeIsolated {
                    if isCancelled { self?.action(false) }
                }
            }
        }
    }
}

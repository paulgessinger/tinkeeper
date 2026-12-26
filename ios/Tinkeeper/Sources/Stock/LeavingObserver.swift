import SwiftUI

extension View {
    /// Says when going back from this page begins (`true`), also with a swipe, and when it is given up (`false`).
    /// A navigation path only changes once the finger has lifted.
    func onLeaving(_ action: @escaping (Bool) -> Void) -> some View {
        background { LeavingObserver(action: action).accessibilityHidden(true) }
    }

    /// For the navigation stack of a tab: the tab bar goes when a page opens, and fades in when it closes.
    func showsTabBar(_ isVisible: Bool) -> some View { modifier(TabBarFade(isVisible: isVisible)) }
}

private struct TabBarFade: ViewModifier {
    let isVisible: Bool
    @State private var isShown = true
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    func body(content: Content) -> some View {
        content
            .toolbarVisibility(isShown ? .visible : .hidden, for: .tabBar)
            .onChange(of: isVisible) {
                // Only fades in. The first time after a launch, a bar that fades out does so once the page has
                // arrived, and flashes over it.
                withAnimation(isVisible && !reducesMotion ? .default : nil) { isShown = isVisible }
            }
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

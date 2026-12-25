import SwiftUI

/// Grey shapes where something will be once it has loaded. Pages use ``SwiftUI/View/skeleton(isLoading:_:)``.
nonisolated enum Skeleton {
    static let fade = Animation.easeInOut(duration: 0.35)
    /// Most answers come before that, and nothing should flash.
    static let delay = Duration.milliseconds(200)
}

/// As high as a line of text, whatever the text size.
struct SkeletonLine: View {
    let width: CGFloat
    let font: Font
    let fill: Color

    /// `fill` is for other backgrounds than the usual one.
    init(_ width: CGFloat, _ font: Font, fill: Color = Theme.fill) {
        self.width = width
        self.font = font
        self.fill = fill
    }

    var body: some View {
        Text(verbatim: " ").font(font).frame(width: width).overlay {
            RoundedRectangle(cornerRadius: 5).fill(fill).padding(.vertical, 3)
        }
    }
}

struct SkeletonBlock: View {
    let width: CGFloat
    let height: CGFloat

    init(_ width: CGFloat, _ height: CGFloat) {
        self.width = width
        self.height = height
    }

    var body: some View { RoundedRectangle(cornerRadius: 6).fill(Theme.fill).frame(width: width, height: height) }
}

/// Names with a line below them, for lists of which the rest is there already.
struct SkeletonRows: View {
    var count = 6
    var hasSecondLine = true

    var body: some View {
        ForEach(0..<count, id: \.self) { index in
            VStack(alignment: .leading, spacing: 2) {
                SkeletonLine([130, 90, 160, 110][index % 4], .body)
                if hasSecondLine { SkeletonLine(80, .subheadline) }
            }
            .skeletonPulse()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(.commonLoading)
            // Once is enough.
            .accessibilityHidden(index > 0)
        }
    }
}

extension EnvironmentValues {
    /// The content is taking its place.
    @Entry fileprivate var isSkeletonLeaving = false
}

extension View {
    /// Shows the skeleton over this view until it has loaded, and fades from one to the other. What is to stay
    /// where it is, such as a name that is known before, is left without ``skeletonPulse(after:)``.
    func skeleton(isLoading: Bool, @ViewBuilder _ skeleton: () -> some View) -> some View {
        modifier(SkeletonSwap(isLoading: isLoading, skeleton: skeleton()))
    }

    /// For the grey shapes: they appear after a moment, breathe, and fade when the content comes.
    func skeletonPulse(after delay: Duration = Skeleton.delay) -> some View { modifier(SkeletonPulse(delay: delay)) }
}

private struct SkeletonSwap<Shapes: View>: ViewModifier {
    let isLoading: Bool
    let skeleton: Shapes
    @State private var hasSkeleton: Bool
    @State private var isRevealed: Bool

    init(isLoading: Bool, skeleton: Shapes) {
        self.isLoading = isLoading
        self.skeleton = skeleton
        _hasSkeleton = State(initialValue: isLoading)
        _isRevealed = State(initialValue: !isLoading)
    }

    func body(content: Content) -> some View {
        content
            // Not a transition, which would make menus appear with an animation of their own.
            .opacity(isRevealed ? 1 : 0)
            // An empty scroll view has no width of its own.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) {
                if hasSkeleton {
                    // Scrolls like the content, or it would glide into place when the navigation bar appears.
                    ScrollView {
                        skeleton
                            .environment(\.isSkeletonLeaving, isRevealed)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .scrollDisabled(true)
                    .allowsHitTesting(false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(.commonLoading)
                    .accessibilityHidden(isRevealed)
                }
            }
            .onChange(of: isLoading) {
                if isLoading {
                    (hasSkeleton, isRevealed) = (true, false)
                } else {
                    withAnimation(Skeleton.fade) { isRevealed = true } completion: {
                        if isRevealed { hasSkeleton = false }
                    }
                }
            }
    }
}

private struct SkeletonPulse: ViewModifier {
    let delay: Duration
    @State private var isShown = false
    @Environment(\.isSkeletonLeaving) private var isLeaving
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    func body(content: Content) -> some View {
        content
            .phaseAnimator(reducesMotion ? [1] : [1, 0.55]) { view, opacity in
                view.opacity(opacity)
            } animation: { _ in .easeInOut(duration: 0.8) }
            .opacity(isShown && !isLeaving ? 1 : 0)
            .task {
                guard (try? await Task.sleep(for: delay)) != nil else { return }
                withAnimation(.easeOut(duration: 0.2)) { isShown = true }
            }
    }
}

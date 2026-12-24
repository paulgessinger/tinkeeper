import SwiftUI

/// Lies over the navigation bar while searching.
///
/// The system's search field cannot be closed while the keyboard is up if it sits at the top of a page in a tab view
/// (iOS 27.2): its close button only takes the focus and gives it back, and never changes `isPresented`.
struct SearchBar: View {
    let prompt: LocalizedStringResource
    @Binding var text: String
    let close: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 10) {
            SearchField(prompt: prompt, text: $text, isFocused: $isFocused)
            Button {
                isFocused = false
                close()
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.medium))
                    .frame(width: 44, height: 44)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel(.stockSearchClose)
        }
        .foregroundStyle(Theme.ink)
        .padding(.horizontal, 16)
        // Not when coming back from a result.
        .onAppear { if text.isEmpty { isFocused = true } }
    }
}

/// Stays above a list, where a search does not take the place of the navigation bar.
struct SearchField: View {
    let prompt: LocalizedStringResource
    @Binding var text: String
    let isFocused: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").accessibilityHidden(true)
            TextField(prompt, text: $text)
                .focused(isFocused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .accessibilityAddTraits(.isSearchField)
                .frame(maxHeight: .infinity)
            if !text.isEmpty {
                Button(.stockSearchClear, systemImage: "xmark.circle.fill") {
                    text = ""
                    isFocused.wrappedValue = true
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(Theme.secondary)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
                .padding(.trailing, -14)
            }
        }
        .foregroundStyle(Theme.ink)
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .fixedSize(horizontal: false, vertical: true)
        .contentShape(.capsule)
        .onTapGesture { isFocused.wrappedValue = true }
        .glassEffect(.regular.interactive(), in: .capsule)
    }
}

import SwiftUI

/// The title of a tab in the wide font, on one line with the buttons. Needs ``SwiftUI/View/pageTitleStyle()``.
///
/// Not in the system's place for large titles: with a view there, the bar and its buttons jump while refreshing
/// (iOS 27.2).
struct PageTitle: ToolbarContent {
    let text: LocalizedStringResource
    var isHidden = false

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Text(text)
                .font(.wide(.largeTitle))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
                .fixedSize()
                .padding(.leading, 3)
                .accessibilityAddTraits(.isHeader)
                .opacity(isHidden ? 0 : 1)
                .accessibilityHidden(isHidden)
        }
        .sharedBackgroundVisibility(.hidden)
    }
}

extension View {
    /// Leaves the place of the title to ``PageTitle``. The back button still uses the navigation title.
    func pageTitleStyle() -> some View {
        toolbarTitleDisplayMode(.inline).toolbar(removing: .title)
    }
}

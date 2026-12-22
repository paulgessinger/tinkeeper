import SwiftUI

/// The large title of a tab in the wide face, on one line with the buttons.
struct PageTitle: ToolbarContent {
    let text: String
    var isHidden = false

    var body: some ToolbarContent {
        ToolbarItem(placement: .largeTitle) {
            Text(text)
                .font(.wide(.largeTitle))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
                .fixedSize()
                .padding(.leading, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
                .opacity(isHidden ? 0 : 1)
                .accessibilityHidden(isHidden)
        }
    }
}

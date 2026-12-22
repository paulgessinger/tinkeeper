import SwiftUI

/// One item as it stands on the shelf, bottom aligned. `scale` 1 is the size in the lists.
struct PackageView: View {
    let shape: PackageShape
    /// Gives a product the same colours everywhere.
    let productId: UUID
    /// Draws only the dashed outline of a missing item.
    var isMissing = false
    var scale: CGFloat = 1

    var body: some View {
        RoundedRectangle(cornerRadius: 3 * scale)
            .fill(isMissing ? .clear : Theme.shelf)
            .strokeBorder(Theme.ghost, style: StrokeStyle(lineWidth: 1, dash: isMissing ? [3, 2.5] : []))
            .frame(width: 20 * scale, height: 32 * scale)
            .accessibilityHidden(true)
    }
}

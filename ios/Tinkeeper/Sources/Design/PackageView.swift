import SwiftUI

/// One item as it stands on the shelf, bottom aligned. `scale` 1 is the size in the lists.
struct PackageView: View {
    let shape: PackageShape
    /// Nil if the user has not chosen one.
    let look: PackageLook?
    /// Gives a product the same colours everywhere.
    let productId: UUID
    /// Draws only the dashed outline of a missing item.
    var isMissing = false
    var scale: CGFloat = 1

    var body: some View {
        PackageDrawing(art: PackageArt(shape: shape, look: look, productId: productId), isMissing: isMissing, scale: scale)
    }
}

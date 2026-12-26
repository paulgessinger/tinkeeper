import SwiftUI

/// The packages that fit side by side on one shelf, missing ones last.
nonisolated struct ShelfLine: Hashable {
    struct Item: Hashable {
        let productId: UUID
        let shape: PackageShape
        let look: PackageLook?
        var isMissing = false

        var width: CGFloat { PackageArt(shape: shape, look: look, productId: productId).size.width }
    }

    private(set) var items: [Item] = []
    /// Items at home that did not fit.
    private(set) var hidden = 0
    let scale: CGFloat
    static let gap: CGFloat = 3
    /// Room for "+123" next to the packages.
    static let labelWidth: CGFloat = 38

    /// - Parameter smallest: Drawings shrink down to this scale before items are left out.
    init(parent: ParentSummary, width: CGFloat, scale: CGFloat = 1, smallest: CGFloat? = nil) {
        let stock = parent.packages.filter { $0.count > 0 }
        let missing = parent.missing?.count ?? 0
        let ghost = Item(
            productId: parent.missing?.productId ?? parent.id, shape: parent.missing?.shape ?? .other,
            look: parent.missing?.look, isMissing: true)

        // Every width includes the gap after it, so the line may be one gap longer.
        func space(_ scale: CGFloat) -> CGFloat { width / scale + Self.gap }
        let stockWidth = stock.reduce(0) { $0 + CGFloat($1.count) * ($1.item.width + Self.gap) }
        let ghostWidth = ghost.width + Self.gap
        let fullWidth = stockWidth + CGFloat(missing) * ghostWidth
        self.scale = min(scale, max(smallest ?? scale, width / max(1, fullWidth - Self.gap)))

        var room = space(self.scale)
        if fullWidth > room + 0.01 {
            // One outline always stays, to show that something is missing.
            let reserved = missing > 0 ? ghostWidth : 0
            if stockWidth > room - reserved { room -= Self.labelWidth / self.scale }
            room -= reserved
            fill: for package in stock {
                for _ in 0..<package.count {
                    guard package.item.width + Self.gap <= room else { break fill }
                    items.append(package.item)
                    room -= package.item.width + Self.gap
                }
            }
            hidden = stock.reduce(0) { $0 + $1.count } - items.count
            let ghosts = missing > 0 ? 1 + Int(max(0, room) / ghostWidth) : 0
            items += Array(repeating: ghost, count: min(missing, ghosts))
        } else {
            items = stock.flatMap { Array(repeating: $0.item, count: $0.count) }
                + Array(repeating: ghost, count: missing)
        }
    }

    /// Where the first `count` packages end, or nil if they are not all drawn.
    func end(of count: Int) -> CGFloat? {
        guard count > 0, hidden == 0, count <= items.count else { return nil }
        return items.prefix(count).reduce(-Self.gap) { $0 + $1.width + Self.gap } * scale
    }
}

nonisolated private extension Package {
    var item: ShelfLine.Item { ShelfLine.Item(productId: productId, shape: shape, look: look) }
}

struct ShelfLineView: View {
    let line: ShelfLine
    /// Whether the number of items left out comes before the packages or after them.
    var labelLeads = true

    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    /// A package on the line. An item that runs out keeps its place and becomes an outline, as outlines count on
    /// from the last product.
    private struct Place: Identifiable {
        struct ID: Hashable {
            let productId: UUID
            let number: Int
        }

        let id: ID
        let item: ShelfLine.Item
    }

    private var places: [Place] {
        var counts: [UUID: Int] = [:]
        return line.items.map { item in
            let number = counts[item.productId, default: 0]
            counts[item.productId] = number + 1
            return Place(id: Place.ID(productId: item.productId, number: number), item: item)
        }
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: ShelfLine.gap * line.scale) {
            if labelLeads || line.hidden == 0 {
                label
                packages(places)
            } else {
                packages(places.filter { !$0.item.isMissing })
                label
                packages(places.filter(\.item.isMissing))
            }
        }
        .accessibilityHidden(true)
    }

    private func packages(_ places: [Place]) -> some View {
        ForEach(places) { place in
            let item = place.item
            ZStack(alignment: .bottom) {
                if item.isMissing {
                    PackageView(shape: item.shape, look: item.look, productId: item.productId, isMissing: true, scale: line.scale)
                } else {
                    PackageView(shape: item.shape, look: item.look, productId: item.productId, scale: line.scale)
                }
            }
            .transition(reducesMotion ? .opacity : .scale(scale: 0.5, anchor: .bottom).combined(with: .opacity))
        }
    }

    @ViewBuilder private var label: some View {
        if line.hidden > 0 {
            Text("+\(line.hidden)")
                .contentTransition(reducesMotion ? .identity : .numericText(value: Double(line.hidden)))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .frame(width: ShelfLine.labelWidth - ShelfLine.gap * line.scale, alignment: labelLeads ? .trailing : .leading)
                .padding(.bottom, 2)
        }
    }
}

/// The board that things stand on.
struct ShelfBoard: View {
    var body: some View {
        Rectangle().fill(Theme.shelf).frame(height: 3).accessibilityHidden(true)
    }
}

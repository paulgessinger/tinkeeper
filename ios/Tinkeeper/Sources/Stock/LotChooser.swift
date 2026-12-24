import SwiftUI

/// The two ways an item leaves. Both can be undone.
nonisolated enum Removal {
    case takeOut, discard

    func one(of lot: Lot) -> EventRequest { request(of: lot, count: 1) }

    func request(of lot: Lot, count: Int) -> EventRequest {
        switch self {
        case .takeOut: .use(id: UUID(), lotId: lot.id, count: count)
        case .discard: .discard(id: UUID(), lotId: lot.id, count: count)
        }
    }
}

extension View {
    /// The same swipe on every row that stands for items in the stock.
    @ViewBuilder func removalSwipes(isEnabled: Bool = true, remove: @escaping (Removal) -> Void) -> some View {
        swipeActions(edge: .trailing) {
            if isEnabled {
                Button(.stockTakeOut, systemImage: "minus") { remove(.takeOut) }.tint(Theme.brand)
                // Without the role, which would take the row away before the server has answered.
                Button(.stockDiscard, systemImage: "trash") { remove(.discard) }.tint(.red)
            }
        }
    }
}

/// Asks which item is meant, earliest date first. Show it only if there is a choice.
struct LotChooser: View {
    /// With their lots. More than one when asked from a parent product's page.
    let products: [Product]
    let locations: [Location]
    let onChoose: (Lot) -> Void

    /// The only lot there is, in which case there is nothing to ask.
    static func onlyChoice(in products: [Product]) -> Lot? {
        let lots = products.flatMap(\.lots)
        return lots.count == 1 ? lots[0] : nil
    }

    var body: some View {
        List(LotChoice.all(in: products)) { choice in
            Button {
                onChoose(choice.lot)
            } label: {
                row(choice)
            }
            .buttonStyle(.plain)
            .listRowInsets(.init(top: 10, leading: 20, bottom: 10, trailing: 20))
            .listRowBackground(Color.clear)
            .listRowSeparatorTint(Theme.hairline)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func row(_ choice: LotChoice) -> some View {
        let art = PackageArt(shape: choice.product.info.shape ?? .other, look: choice.product.info.look, productId: choice.product.id)
        return HStack(spacing: 12) {
            PackageDrawing(art: art, scale: art.scale(filling: CGSize(width: 44, height: 42)))
                .frame(width: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(StockText.name(of: choice.product))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                place(of: choice)
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let date = choice.lot.expiresOn {
                let label = Text(date.date, format: .dateTime.day().month().year()).font(.subheadline)
                if choice.isFirstToExpire {
                    label
                        .fontWeight(.semibold)
                        .foregroundStyle(Theme.onTag)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Theme.tag, in: .rect(cornerRadius: 5))
                } else {
                    label.foregroundStyle(Theme.ink)
                }
            } else {
                Text(.lotNoDate).font(.subheadline).foregroundStyle(Theme.secondary)
            }
        }
        .frame(minHeight: 48)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    /// The weight stands out, as it may be all that is different.
    private func place(of choice: LotChoice) -> Text {
        let lot = choice.lot, name = StockText.names(of: [lot.locationId], in: locations).first
        let place = [name, String(localized: .lotCountThere(count: lot.count))].compactMap(\.self).joined(separator: ", ")
        guard let weight = StockText.weight(of: lot, in: choice.product) else { return Text(place) }
        return Text("\(place), \(Text(weight).foregroundStyle(Theme.ink).fontWeight(.semibold))")
    }
}

/// The question as a sheet, for one item.
struct LotChooserSheet: View {
    var removal = Removal.takeOut
    let products: [Product]
    let locations: [Location]
    let onChoose: (Lot) -> Void
    @Environment(\.dismiss) private var dismiss

    private var parentName: String? { products.first?.parent.name }

    var body: some View {
        NavigationStack {
            LotChooser(products: products, locations: locations, onChoose: onChoose)
                .navigationTitle(removal == .discard ? .lotDiscardWhich : .lotWhich)
                .navigationSubtitle(parentName.map { Text(.parentProductsOf(parent: $0)) } ?? Text(verbatim: ""))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(.commonCancel, systemImage: "xmark") { dismiss() }
                    }
                }
        }
        .presentationDetents([.medium, .large])
    }
}

nonisolated struct LotChoice: Identifiable, Hashable {
    let product: Product
    let lot: Lot
    /// Marked, unless another lot has the same date or there is nothing to compare with.
    var isFirstToExpire = false

    var id: UUID { lot.id }

    static func all(in products: [Product]) -> [LotChoice] {
        var choices = products
            .flatMap { product in product.lots.map { LotChoice(product: product, lot: $0) } }
            .sorted { a, b in
                switch (a.lot.expiresOn, b.lot.expiresOn) {
                case let (x?, y?): x < y
                case (_?, nil): true
                case (nil, _): false
                }
            }
        if choices.count > 1, let first = choices[0].lot.expiresOn, first != choices[1].lot.expiresOn {
            choices[0].isFirstToExpire = true
        }
        return choices
    }
}

#if DEBUG
#Preview {
    if let parent: ParentDetail = try? ExampleAPI.load("parent"), let stock: Stock = try? ExampleAPI.load("stock") {
        LotChooser(products: parent.products, locations: stock.locations) { _ in }
    }
}
#endif

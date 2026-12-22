import SwiftUI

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

    private var choices: [(product: Product, lot: Lot)] {
        products
            .flatMap { product in product.lots.map { (product, $0) } }
            .sorted { a, b in
                switch (a.1.expiresOn, b.1.expiresOn) {
                case let (x?, y?): x < y
                case (_?, nil): true
                case (nil, _): false
                }
            }
    }

    var body: some View {
        List(choices, id: \.lot.id) { choice in
            Button {
                onChoose(choice.lot)
            } label: {
                VStack(alignment: .leading) {
                    Text(choice.product.displayName)
                    Text(locations.first { $0.id == choice.lot.locationId }?.name ?? "")
                    if let date = choice.lot.expiresOn {
                        Text(date.date, format: .dateTime.day().month().year())
                    }
                }
            }
        }
    }
}

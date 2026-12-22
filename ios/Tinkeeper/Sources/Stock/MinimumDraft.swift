import SwiftUI

/// A minimum being edited.
nonisolated struct MinimumDraft: Equatable {
    var count = 1
    var amount: Double?
    /// Nil means a number of items.
    var unit: ProductDraft.SizeUnit?

    init(_ minimum: Minimum? = nil) {
        guard let minimum else { return }
        let isLarge = minimum.value >= 1000
        switch minimum.unit {
        case .items: count = Int(minimum.value)
        case .gram: unit = isLarge ? .kilogram : .gram
        case .millilitre: unit = isLarge ? .litre : .millilitre
        }
        amount = unit.map { minimum.value / $0.factor }
    }

    /// Nil while there is no usable amount.
    var minimum: Minimum? {
        guard let unit else { return Minimum(value: Double(count), unit: .items) }
        guard let amount, amount > 0, amount * unit.factor <= 10_000_000 else { return nil }
        return Minimum(value: amount * unit.factor, unit: unit.base == .gram ? .gram : .millilitre)
    }

    /// For a picker of ``unit``.
    @MainActor @ViewBuilder static var unitChoices: some View {
        Text("Items").tag(ProductDraft.SizeUnit?.none)
        ForEach(ProductDraft.SizeUnit.allCases, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
    }
}

nonisolated extension Minimum {
    /// Whether a product of this size adds to it.
    func counts(_ size: Size?) -> Bool {
        switch unit {
        case .items: true
        case .gram: size?.unit == .gram
        case .millilitre: size?.unit == .millilitre
        }
    }
}

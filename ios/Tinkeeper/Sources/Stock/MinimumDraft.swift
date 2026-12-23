import SwiftUI

/// A minimum being edited.
nonisolated struct MinimumDraft: Equatable {
    /// Of items or pieces.
    var count = 1
    var amount: Double?
    /// Nil means a number of items.
    var unit: SizeUnit?

    init(_ minimum: Minimum? = nil) {
        guard let minimum else { return }
        unit = minimum.sizeUnit.map { SizeUnit(for: minimum.value, in: $0) }
        if isCounted {
            count = Int(minimum.value)
        } else {
            amount = unit.map { minimum.value / $0.factor }
        }
    }

    /// In whole numbers.
    var isCounted: Bool { unit == nil || unit == .pieces }

    /// Nil while there is no usable amount.
    var minimum: Minimum? {
        if isCounted { return Minimum(value: Double(count), unit: unit == nil ? .items : .pieces) }
        guard let unit else { return nil }
        guard let amount, amount > 0, amount * unit.factor <= 10_000_000 else { return nil }
        return Minimum(value: amount * unit.factor, unit: unit.base == .gram ? .gram : .millilitre)
    }

    /// For a picker of ``unit``.
    @MainActor @ViewBuilder static var unitChoices: some View {
        Text(.parentMinimumItems).tag(SizeUnit?.none)
        ForEach(SizeUnit.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
    }
}

nonisolated extension Minimum {
    /// Nil for a number of items.
    var sizeUnit: Size.Unit? {
        switch unit {
        case .items: nil
        case .gram: .gram
        case .millilitre: .millilitre
        case .pieces: .pieces
        }
    }

    /// Whether an item adds to it that has this weight, of a product of this size.
    func counts(_ size: Size?, weight: Int? = nil) -> Bool {
        guard let sizeUnit else { return true }
        return size?.unit == sizeUnit || (unit == .gram && weight != nil)
    }
}

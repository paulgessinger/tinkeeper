import Foundation

/// A product being edited, and what has to be sent for it.
nonisolated struct ProductDraft: Equatable {
    enum SizeUnit: String, CaseIterable {
        case gram = "g", kilogram = "kg", millilitre = "ml", litre = "l"

        var factor: Double { self == .kilogram || self == .litre ? 1000 : 1 }
        var base: Size.Unit { self == .gram || self == .kilogram ? .gram : .millilitre }
    }

    var name: String
    var brand: String
    var amount: Double?
    var unit: SizeUnit
    var shape: PackageShape?
    /// Fields to go back to what was looked up. Later changes to them do not count.
    private(set) var resets: Set<ProductField> = []

    private let original: ProductInfo
    /// The user's own values, which can be reset.
    let editedFields: Set<ProductField>

    static let editableFields: [ProductField] = [.name, .brand, .size, .shape]

    init(_ product: Product) {
        original = product.info
        editedFields = Set(product.editedFields).intersection(Self.editableFields)
        name = product.info.name ?? ""
        brand = product.info.brand ?? ""
        shape = product.info.shape
        let size = product.info.size
        let isLarge = (size?.value ?? 0) >= 1000
        unit = switch size?.unit {
        case .millilitre: isLarge ? .litre : .millilitre
        case .gram, nil: isLarge ? .kilogram : .gram
        }
        amount = size.map { $0.value / unit.factor }
    }

    mutating func toggleReset(_ field: ProductField) {
        if resets.remove(field) == nil { resets.insert(field) }
    }

    var size: Size? {
        guard let amount, amount > 0 else { return nil }
        return Size(value: amount * unit.factor, unit: unit.base)
    }

    /// Only what was changed, so that everything else keeps following its source.
    var update: ProductUpdate {
        var update = ProductUpdate()
        func change<T: Equatable>(
            _ field: ProductField, _ path: WritableKeyPath<ProductInfo, T?>, to value: T?
        ) {
            if resets.contains(field) {
                update.reset.append(field)
            } else if let value {
                if value != original[keyPath: path] { update.edits[keyPath: path] = value }
            } else if original[keyPath: path] != nil {
                update.clear.append(field)
            }
        }
        change(.name, \.name, to: Self.text(name))
        change(.brand, \.brand, to: Self.text(brand))
        change(.size, \.size, to: size)
        change(.shape, \.shape, to: shape)
        return update
    }

    var isChanged: Bool { update != ProductUpdate() }

    private static func text(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

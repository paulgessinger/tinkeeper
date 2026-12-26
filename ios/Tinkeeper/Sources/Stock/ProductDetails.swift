import Foundation

nonisolated enum SizeUnit: String, CaseIterable {
    case gram = "g", kilogram = "kg", millilitre = "ml", litre = "l", pieces

    /// The one to show an amount in, which is in the base unit.
    init(for value: Double, in base: Size.Unit) {
        let isLarge = value >= 1000
        self = switch base {
        case .gram: isLarge ? .kilogram : .gram
        case .millilitre: isLarge ? .litre : .millilitre
        case .pieces: .pieces
        }
    }

    var title: String { self == .pieces ? String(localized: .unitPieces) : rawValue }
    var factor: Double { self == .kilogram || self == .litre ? 1000 : 1 }

    var base: Size.Unit {
        switch self {
        case .gram, .kilogram: .gram
        case .millilitre, .litre: .millilitre
        case .pieces: .pieces
        }
    }
}

nonisolated extension ProductField {
    var title: LocalizedStringResource {
        switch self {
        case .name: .fieldName
        case .brand: .fieldBrand
        case .size: .fieldSize
        case .categories: .fieldCategories
        case .shape: .fieldShape
        case .look: .fieldLook
        case .picture: .fieldPicture
        }
    }
}

/// A product's own details as typed, whether it is new or being edited.
nonisolated struct ProductDetails: Equatable {
    var name = ""
    var brand = ""
    var size = ""
    var unit = SizeUnit.gram
    var shape: PackageShape? {
        didSet { if let look, !look.fits(shape) { self.look = nil } }
    }
    /// Nil leaves it to the id of the product.
    var look: PackageLook?
    /// A tray holds eggs, which often have a weight as their size. They could not be taken out one by one with it.
    var wantsPieces: Bool { shape == .tray && unit != .pieces }

    init(_ info: ProductInfo? = nil) {
        name = info?.name ?? ""
        brand = info?.brand ?? ""
        shape = info?.shape
        look = info?.look
        guard let known = info?.size else { return }
        unit = SizeUnit(for: known.value, in: known.unit)
        size = AmountField.format(known.value / unit.factor)
    }

    /// Only whole numbers.
    static let pieces = 1.0...10_000

    var parsedSize: Size? {
        guard let value = AmountField.parse(size), value > 0 else { return nil }
        if unit == .pieces, !Self.pieces.contains(value) || value != value.rounded() { return nil }
        return Size(value: value * unit.factor, unit: unit.base)
    }

    /// Name, brand and size, without what is empty.
    var info: ProductInfo {
        let name = name.trimmed, brand = brand.trimmed
        return ProductInfo(name: name.isEmpty ? nil : name, brand: brand.isEmpty ? nil : brand, size: parsedSize)
    }

    var hasInvalidSize: Bool { !size.trimmed.isEmpty && parsedSize == nil }

    /// An untouched size stays as it was, whatever rounding its text had.
    func hasSameSize(as info: ProductInfo) -> Bool {
        let shown = Self(info)
        return size.trimmed == shown.size && (unit == shown.unit || size.trimmed.isEmpty)
    }

    /// The fields that are empty and that it can fill.
    private func missing(from info: ProductInfo) -> [ProductField] {
        var fields: [ProductField] = []
        if name.trimmed.isEmpty, info.name != nil { fields.append(.name) }
        if brand.trimmed.isEmpty, info.brand != nil { fields.append(.brand) }
        if size.trimmed.isEmpty, info.size != nil { fields.append(.size) }
        return fields
    }

    /// Fills what is empty, or still as `before` had filled it.
    mutating func useMissing(from info: ProductInfo, insteadOf before: ProductInfo? = nil) {
        var fields = missing(from: info)
        if let before {
            if info.name != nil, before.name != nil, isSame(.name, as: before) { fields.append(.name) }
            if info.brand != nil, before.brand != nil, isSame(.brand, as: before) { fields.append(.brand) }
            if info.size != nil, before.size != nil, isSame(.size, as: before) { fields.append(.size) }
        }
        for field in fields { use(field, from: info) }
    }

    /// Takes over what the product database says.
    mutating func use(_ field: ProductField, from info: ProductInfo) {
        let shown = Self(info)
        switch field {
        case .name: name = shown.name
        case .brand: brand = shown.brand
        case .size: (size, unit) = (shown.size, shown.unit)
        case .shape: shape = shown.shape
        case .look: look = shown.look
        case .categories, .picture: break
        }
    }

    /// Whether a field still says what it said before.
    func isSame(_ field: ProductField, as info: ProductInfo) -> Bool {
        switch field {
        case .name: name.trimmed == info.name ?? ""
        case .brand: brand.trimmed == info.brand ?? ""
        case .size: hasSameSize(as: info)
        case .shape: shape == info.shape
        case .look: look == info.look
        case .categories, .picture: true
        }
    }
}

/// A parent product's settings as typed, whether it is new or being edited.
nonisolated struct ParentDraft: Equatable {
    var name = ""
    /// Nil means no minimum.
    var minimum: MinimumDraft?
    var asksForExpiry = false
    var asksForWeight = false
    /// Nil until somebody has decided it. It then depends on the size of the product.
    var asksForAmount: Bool?
    var defaultLocationId: UUID?
}

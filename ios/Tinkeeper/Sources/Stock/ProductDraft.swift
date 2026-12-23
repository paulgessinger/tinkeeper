import Foundation

/// A product being edited, and what has to be sent for it.
nonisolated struct ProductDraft: Equatable {
    var details: ProductDetails
    /// Fields to go back to what was looked up. Later changes to them do not count.
    private(set) var resets: Set<ProductField> = []

    private let original: ProductInfo
    /// The user's own values, which can be reset.
    let editedFields: Set<ProductField>

    static let editableFields: [ProductField] = [.name, .brand, .size, .shape]

    init(_ product: Product) {
        original = product.info
        editedFields = Set(product.editedFields).intersection(Self.editableFields)
        details = ProductDetails(product.info)
    }

    mutating func toggleReset(_ field: ProductField) {
        if resets.remove(field) == nil { resets.insert(field) }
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
        change(.name, \.name, to: Self.text(details.name))
        change(.brand, \.brand, to: Self.text(details.brand))
        change(.size, \.size, to: details.hasSameSize(as: original) ? original.size : details.parsedSize)
        change(.shape, \.shape, to: details.shape)
        return update
    }

    var isChanged: Bool { update != ProductUpdate() }
    var canSave: Bool { isChanged && (resets.contains(.size) || !details.hasInvalidSize) }

    private static func text(_ text: String) -> String? {
        text.trimmed.isEmpty ? nil : text.trimmed
    }
}

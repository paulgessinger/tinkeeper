import Foundation

/// A product being edited, and what has to be sent for it.
nonisolated struct ProductDraft: Equatable {
    enum Parent: Equatable {
        case existing(ParentRef)
        /// Created when saving, with the same id each time.
        case new(ParentCreate)

        var id: UUID {
            switch self {
            case let .existing(parent): parent.id
            case let .new(request): request.id
            }
        }

        var name: String {
            switch self {
            case let .existing(parent): parent.name
            case let .new(request): request.name
            }
        }
    }

    var details: ProductDetails
    var parent: Parent
    private let original: ProductInfo
    private let originalParentId: UUID
    /// Those with the user's own values.
    private let editedFields: Set<ProductField>
    let lookedUp: ProductInfo?

    init(_ product: Product) {
        original = product.info
        editedFields = Set(product.editedFields)
        lookedUp = product.lookedUp
        details = ProductDetails(product.info)
        parent = .existing(product.parent)
        originalParentId = product.parent.id
    }

    /// With what is typed now.
    func contribution(_ missing: Contribution) -> Contribution? {
        let name = details.name.trimmed, brand = details.brand.trimmed
        return Contribution(
            code: missing.code,
            info: ProductInfo(
                name: name.isEmpty ? nil : name, brand: brand.isEmpty ? nil : brand, size: details.parsedSize),
            fallback: parent.name)
    }

    /// Only what was changed, so that everything else keeps following its source.
    var update: ProductUpdate {
        var update = ProductUpdate(parentId: movesToAnotherParent ? parent.id : nil)
        func change<T: Equatable>(
            _ field: ProductField, _ path: WritableKeyPath<ProductInfo, T?>, to value: T?
        ) {
            guard !details.isSame(field, as: original) else { return }
            if editedFields.contains(field), details.isSame(field, as: lookedUp ?? ProductInfo()) {
                // Follows the database again, also when that changes.
                update.reset.append(field)
            } else if let value {
                update.edits[keyPath: path] = value
            } else {
                update.clear.append(field)
            }
        }
        change(.name, \.name, to: Self.text(details.name))
        change(.brand, \.brand, to: Self.text(details.brand))
        change(.size, \.size, to: details.parsedSize)
        change(.shape, \.shape, to: details.shape)
        change(.look, \.look, to: details.look)
        return update
    }

    var movesToAnotherParent: Bool { parent.id != originalParentId }
    var isChanged: Bool { update != ProductUpdate() }
    var canSave: Bool { isChanged && !details.hasInvalidSize }

    private static func text(_ text: String) -> String? {
        text.trimmed.isEmpty ? nil : text.trimmed
    }
}

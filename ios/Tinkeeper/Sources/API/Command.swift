import Foundation

/// A change that somebody made, in the format of `api/commands.md`. The rules carry it out, and it is kept for a server.
nonisolated struct Command: Codable, Equatable {
    let id: UUID
    let madeAt: Date
    /// The number of the household as this phone knew it. Nil if it has no server.
    var seen: Int64?
    let content: CommandContent
}

/// What makes a lot unique. Commands do not name it by its id.
nonisolated struct LotRef: Codable, Equatable {
    let productId: UUID
    let locationId: UUID
    let expiresOn: LocalDate?
    let weight: Int?
    let left: Part?

    init(_ lot: Lot) {
        (productId, locationId, expiresOn) = (lot.productId, lot.locationId, lot.expiresOn)
        (weight, left) = (lot.weight, lot.left)
    }
}

/// Only the fields that the type has may be set. The rules do not understand it otherwise.
nonisolated struct CommandContent: Codable, Equatable {
    enum Kind: String, Codable {
        case add, use, discard, move, setExpiry = "set_expiry", setWeight = "set_weight", setLeft = "set_left"
        case correct, undo
        case addToInbox = "add_to_inbox", resolveInbox = "resolve_inbox", discardInbox = "discard_inbox"
        case createLocation = "create_location", renameLocation = "rename_location", deleteLocation = "delete_location"
        case createParent = "create_parent", editParent = "edit_parent", deleteParent = "delete_parent"
        case mergeParent = "merge_parent"
        case createProduct = "create_product", editProduct = "edit_product", deleteProduct = "delete_product"
        case setBarcode = "set_barcode"
    }

    let type: Kind
    var lot: LotRef?
    var eventId: UUID?
    var itemId: UUID?
    var productId: UUID?
    var parentId: UUID?
    var intoId: UUID?
    var locationId: UUID?
    var expiresOn: LocalDate?
    var weight: Int?
    var left: Part?
    var amount: Part?
    var count: Int?
    var price: Price?
    var receiptLineId: UUID?
    var delta: Int?
    var code: String?
    var scans: Int?
    var itemsPerScan: Int?
    var name: String?
    var defaultLocationId: UUID?
    var minimum: Minimum?
    var noMinimum: Bool?
    var asksForExpiry: Bool?
    var asksForWeight: Bool?
    var asksForAmount: Bool?
    var productCount: Int?
    var barcode: Barcode?
    var edits: ProductInfo?
    var clear: [ProductField]?
    var reset: [ProductField]?
}

nonisolated extension CommandContent {
    /// Where something is to go. It has to be there, unlike a location that is itself changed.
    var usedLocationId: UUID? {
        switch type {
        case .createLocation, .renameLocation, .deleteLocation: nil
        default: locationId ?? defaultLocationId
        }
    }

    static func parent(_ new: ParentCreate) -> Self {
        Self(
            type: .createParent, parentId: new.id, name: new.name, defaultLocationId: new.defaultLocationId,
            minimum: new.minimum, asksForExpiry: new.asksForExpiry, asksForWeight: new.asksForWeight,
            asksForAmount: new.asksForAmount)
    }

    /// Only what is different, as somebody else may have changed the rest by the time a server gets this. Nil if
    /// nothing is.
    static func edit(_ old: ParentSummary, to new: ParentUpdate) -> Self? {
        func changed<T: Equatable>(_ old: T, _ new: T) -> T? { old == new ? nil : new }
        let edit = Self(
            type: .editParent, parentId: old.id, name: changed(old.name, new.name),
            defaultLocationId: changed(old.defaultLocationId, new.defaultLocationId),
            minimum: old.minimum == new.minimum ? nil : new.minimum,
            noMinimum: old.minimum != nil && new.minimum == nil ? true : nil,
            asksForExpiry: changed(old.asksForExpiry, new.asksForExpiry),
            asksForWeight: changed(old.asksForWeight, new.asksForWeight),
            asksForAmount: changed(old.asksForAmount, new.asksForAmount))
        let isEmpty = edit.name == nil && edit.defaultLocationId == nil && edit.minimum == nil && edit.noMinimum == nil
            && edit.asksForExpiry == nil && edit.asksForWeight == nil && edit.asksForAmount == nil
        return isEmpty ? nil : edit
    }

    static func event(_ request: EventRequest, lot: (UUID) throws -> LotRef) rethrows -> Self {
        switch request {
        case let .add(_, productId, locationId, expiresOn, weight, left, count, receipt):
            Self(
                type: .add, productId: productId, locationId: locationId, expiresOn: expiresOn, weight: weight,
                left: left, count: count, price: receipt?.price(of: count), receiptLineId: receipt?.lineId)
        case let .use(_, lotId, count, amount): try Self(type: .use, lot: lot(lotId), amount: amount, count: count)
        case let .discard(_, lotId, count, amount):
            try Self(type: .discard, lot: lot(lotId), amount: amount, count: count)
        case let .move(_, lotId, locationId, count):
            try Self(type: .move, lot: lot(lotId), locationId: locationId, count: count)
        case let .setExpiry(_, lotId, expiresOn, count):
            try Self(type: .setExpiry, lot: lot(lotId), expiresOn: expiresOn, count: count)
        case let .setWeight(_, lotId, weight, count):
            try Self(type: .setWeight, lot: lot(lotId), weight: weight, count: count)
        case let .setLeft(_, lotId, left, count):
            try Self(type: .setLeft, lot: lot(lotId), left: left, count: count)
        case let .correct(_, lotId, delta): try Self(type: .correct, lot: lot(lotId), delta: delta)
        case let .undo(_, eventId): Self(type: .undo, eventId: eventId)
        }
    }
}

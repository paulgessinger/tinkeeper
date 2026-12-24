import Foundation

// The API contract, see `api/openapi.json`. Names match the server's, which writes them in
// snake_case. Every type here is checked against `api/examples` in ContractTests.

nonisolated struct Size: Codable, Hashable {
    /// Pieces are whole numbers, such as the eggs in a box.
    enum Unit: String, Codable { case gram = "g", millilitre = "ml", pieces }

    var value: Double
    var unit: Unit
}

nonisolated enum PackageShape: String, Codable, CaseIterable {
    case tin, can, jar, bottle, carton, box, bag, pouch, tub, tube, shaker, tray, punnet, bar, loaf, wedge, net, block,
        pack, cone, jug, bunch, fruit, head, clamshell, sausage, wine, beer, soda, sodaglass, crate, multipack, portion,
        foil, babyjar, bucket, sack, cup, canister, squeeze, oiltin, juicebox, jerrycan, flattin, filmtray, sachet,
        spout, container, zipbag, wheel, parcel, roll, butter, vacuum, baginbox, sixpack, sparkling, spirits, spray,
        dasher, mill, clipjar, capsules, spaghetti, veg, bulb, herbpot, baguette, bun, popsicle, other

    /// A newer server may know more shapes.
    init(from decoder: any Decoder) throws {
        self = try Self(rawValue: decoder.singleValueContainer().decode(String.self)) ?? .other
    }
}

/// A drawing and its colours, by their names in `packages.json`.
nonisolated struct PackageLook: Codable, Hashable {
    /// As the shape. A box is a `tall-box` or a `flat-box`.
    var drawing: String
    var palette: String
}

nonisolated enum ProductField: String, Codable, CaseIterable {
    case name, brand, size, categories, shape, look, picture
}

nonisolated struct ProductInfo: Codable, Hashable {
    var name: String?
    var brand: String?
    var size: Size?
    var categories: [String]?
    var shape: PackageShape?
    /// Chosen by the user. Without it, the id of the product decides.
    var look: PackageLook?
    /// Path on the server. Loading it needs the session, see ``TinkeeperAPI/picture(at:)``.
    var picture: String?
}

nonisolated struct Location: Codable, Hashable, Identifiable {
    let id: UUID
    var name: String
}

nonisolated struct ParentRef: Codable, Hashable, Identifiable {
    let id: UUID
    var name: String
}

nonisolated struct Package: Codable, Hashable {
    let productId: UUID
    var shape: PackageShape
    var look: PackageLook?
    var count: Int
}

/// How much should always be at home.
nonisolated struct Minimum: Codable, Hashable {
    enum Unit: String, Codable { case items, gram = "g", millilitre = "ml", pieces }

    var value: Double
    var unit: Unit
}

nonisolated struct ParentSummary: Codable, Hashable, Identifiable {
    let id: UUID
    var name: String
    var count: Int
    /// All its products, also those that are not at home now.
    var productCount = 0
    var minimum: Minimum?
    /// What counts towards the minimum, in its unit.
    var held: Double?
    /// Items at home that do not count, because no weight or size of that kind is known.
    var uncounted = 0
    /// What all items at home hold together. Nil without any, or if it is not known for all of them.
    var total: Size?
    var isLow: Bool
    var defaultLocationId: UUID
    var asksForExpiry: Bool
    var asksForWeight = false
    var locationIds: [UUID]
    var nextExpiry: LocalDate?
    var packages: [Package]
    /// What to draw for the part that is missing.
    var missing: Package?
}

nonisolated extension ParentSummary {
    /// Not of products with a size, as their items are all the same.
    func asksForWeight(ofSize size: Size?) -> Bool { asksForWeight && size == nil }
}

nonisolated struct ParentCreate: Codable, Hashable {
    let id: UUID
    var name: String
    var defaultLocationId: UUID
    var minimum: Minimum?
    var asksForExpiry = false
    var asksForWeight = false
}

nonisolated struct ParentUpdate: Codable, Hashable {
    var name: String
    var defaultLocationId: UUID
    var minimum: Minimum?
    var asksForExpiry: Bool
    var asksForWeight: Bool

    /// The server wants every field, including an absent minimum.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(defaultLocationId, forKey: .defaultLocationId)
        try container.encode(minimum, forKey: .minimum)
        try container.encode(asksForExpiry, forKey: .asksForExpiry)
        try container.encode(asksForWeight, forKey: .asksForWeight)
    }
}

nonisolated struct ParentMerge: Codable, Hashable {
    var intoId: UUID
}

nonisolated struct Lot: Codable, Hashable, Identifiable {
    let id: UUID
    let productId: UUID
    var locationId: UUID
    var expiresOn: LocalDate?
    /// Of one item, in grams. Nil if it was not weighed.
    var weight: Int?
    var count: Int
}

nonisolated struct Barcode: Codable, Hashable {
    var code: String
    var itemsPerScan = 1
}

nonisolated struct Product: Codable, Hashable, Identifiable {
    let id: UUID
    var parent: ParentRef
    var info: ProductInfo
    var displayName: String
    var editedFields: [ProductField]
    /// What the product database says, without local edits.
    var lookedUp: ProductInfo?
    var barcodes: [Barcode]
    var count: Int
    var lots: [Lot]
}

nonisolated struct ProductCreate: Codable, Hashable {
    let id: UUID
    var parentId: UUID
    var barcode: Barcode?
    /// Only what the user typed or changed, not what was looked up.
    var edits = ProductInfo()
}

nonisolated struct ProductUpdate: Codable, Hashable {
    var parentId: UUID?
    var edits = ProductInfo()
    /// Makes fields deliberately empty, whatever other sources say.
    var clear: [ProductField] = []
    /// Removes the local edit of these fields.
    var reset: [ProductField] = []
}

nonisolated struct ParentDetail: Codable, Hashable {
    var parent: ParentSummary
    var products: [Product]
    var lastEvent: StockEvent?
}

nonisolated struct ParentProducts: Codable, Hashable, Identifiable {
    var parent: ParentSummary
    /// All of them, also those that are not at home now.
    var products: [Product]

    var id: UUID { parent.id }
}

nonisolated struct ProductList: Codable, Hashable {
    /// By name, also those without products.
    var parents: [ParentProducts]
}

nonisolated struct ExpiringLot: Codable, Hashable, Identifiable {
    let lotId: UUID
    let productId: UUID
    var parent: ParentRef
    var shape: PackageShape
    var look: PackageLook?
    var expiresOn: LocalDate
    /// Of one item, in grams.
    var weight: Int?
    var count: Int

    var id: UUID { lotId }
}

nonisolated struct Stock: Codable, Hashable {
    var parents: [ParentSummary]
    var useSoon: [ExpiringLot]
    var locations: [Location]
    var inboxCount: Int
}

/// A change to send. Keep the same `id` when sending it again, so that it counts once.
nonisolated enum EventRequest: Codable, Hashable, Identifiable {
    case add(
        id: UUID, productId: UUID, locationId: UUID, expiresOn: LocalDate?, weight: Int? = nil, count: Int,
        receipt: ReceiptMark? = nil)
    case use(id: UUID, lotId: UUID, count: Int)
    case discard(id: UUID, lotId: UUID, count: Int)
    case move(id: UUID, lotId: UUID, locationId: UUID, count: Int)
    case setExpiry(id: UUID, lotId: UUID, expiresOn: LocalDate?, count: Int)
    /// Of one item, in grams.
    case setWeight(id: UUID, lotId: UUID, weight: Int?, count: Int)
    case correct(id: UUID, lotId: UUID, delta: Int)
    case undo(id: UUID, eventId: UUID)

    var id: UUID {
        switch self {
        case let .add(id, _, _, _, _, _, _), let .use(id, _, _), let .discard(id, _, _),
             let .move(id, _, _, _), let .setExpiry(id, _, _, _), let .setWeight(id, _, _, _), let .correct(id, _, _),
             let .undo(id, _): id
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type, id, productId, locationId, expiresOn, weight, count, lotId, delta, eventId, price, receiptLineId
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        switch self {
        case let .add(_, productId, locationId, expiresOn, weight, count, receipt):
            try container.encode("add", forKey: .type)
            try container.encode(productId, forKey: .productId)
            try container.encode(locationId, forKey: .locationId)
            try container.encode(expiresOn, forKey: .expiresOn)
            try container.encode(weight, forKey: .weight)
            try container.encode(count, forKey: .count)
            if let receipt {
                try container.encode(receipt.lineId, forKey: .receiptLineId)
                try container.encodeIfPresent(receipt.price(of: count), forKey: .price)
            }
        case let .use(_, lotId, count), let .discard(_, lotId, count):
            let isUse = if case .use = self { true } else { false }
            try container.encode(isUse ? "use" : "discard", forKey: .type)
            try container.encode(lotId, forKey: .lotId)
            try container.encode(count, forKey: .count)
        case let .move(_, lotId, locationId, count):
            try container.encode("move", forKey: .type)
            try container.encode(lotId, forKey: .lotId)
            try container.encode(locationId, forKey: .locationId)
            try container.encode(count, forKey: .count)
        case let .setExpiry(_, lotId, expiresOn, count):
            try container.encode("set_expiry", forKey: .type)
            try container.encode(lotId, forKey: .lotId)
            try container.encode(expiresOn, forKey: .expiresOn)
            try container.encode(count, forKey: .count)
        case let .setWeight(_, lotId, weight, count):
            try container.encode("set_weight", forKey: .type)
            try container.encode(lotId, forKey: .lotId)
            try container.encode(weight, forKey: .weight)
            try container.encode(count, forKey: .count)
        case let .correct(_, lotId, delta):
            try container.encode("correct", forKey: .type)
            try container.encode(lotId, forKey: .lotId)
            try container.encode(delta, forKey: .delta)
        case let .undo(_, eventId):
            try container.encode("undo", forKey: .type)
            try container.encode(eventId, forKey: .eventId)
        }
    }

    /// Only for requests saved on the phone. The server never sends them.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys) throws -> T { try container.decode(T.self, forKey: key) }
        let id: UUID = try value(.id)
        let expiresOn = try container.decodeIfPresent(LocalDate.self, forKey: .expiresOn)
        let weight = try container.decodeIfPresent(Int.self, forKey: .weight)
        self = switch try value(.type) as StockEvent.Kind {
        case .add:
            try .add(
                id: id, productId: value(.productId), locationId: value(.locationId), expiresOn: expiresOn,
                weight: weight, count: value(.count),
                receipt: container.decodeIfPresent(UUID.self, forKey: .receiptLineId).map { lineId in
                    let price = try container.decodeIfPresent(Price.self, forKey: .price)
                    let count: Int = try value(.count)
                    return ReceiptMark(
                        lineId: lineId, amount: price.map { Int(($0.value * Double(count) * 100).rounded()) } ?? 0,
                        currency: price?.currency ?? "")
                })
        case .use: try .use(id: id, lotId: value(.lotId), count: value(.count))
        case .discard: try .discard(id: id, lotId: value(.lotId), count: value(.count))
        case .move:
            try .move(id: id, lotId: value(.lotId), locationId: value(.locationId), count: value(.count))
        case .setExpiry: try .setExpiry(id: id, lotId: value(.lotId), expiresOn: expiresOn, count: value(.count))
        case .setWeight: try .setWeight(id: id, lotId: value(.lotId), weight: weight, count: value(.count))
        case .correct: try .correct(id: id, lotId: value(.lotId), delta: value(.delta))
        case .undo: try .undo(id: id, eventId: value(.eventId))
        }
    }
}

nonisolated struct StockEvent: Codable, Hashable, Identifiable {
    enum Kind: String, Codable {
        case add, use, discard, move, setExpiry = "set_expiry", setWeight = "set_weight", correct, undo
    }

    struct Moved: Codable, Hashable {
        let count: Int
        /// Name of the place they are in now.
        let location: String
    }

    struct Dated: Codable, Hashable {
        let count: Int
        /// The date they have now.
        let expiresOn: LocalDate?
    }

    struct Weighed: Codable, Hashable {
        let count: Int
        /// What one of them weighs now, in grams.
        let weight: Int?
    }

    let id: UUID
    let type: Kind
    let productId: UUID
    let productName: String
    let parent: ParentRef
    /// Then there is no page to open.
    var parentDeleted = false
    let delta: Int
    /// Only for a move and for undoing one.
    var moved: Moved?
    /// Only for a new expiry date and for undoing one.
    var dated: Dated?
    /// Only for a new weight and for undoing one.
    var weighed: Weighed?
    /// Of one item, in grams, if it was weighed. Only for items added, taken out or corrected, and for undoing that.
    var weight: Int?
    let userName: String
    let createdAt: Date
    let undoes: UUID?
    let undoneBy: UUID?
}

nonisolated struct EventResult: Codable, Hashable {
    let event: StockEvent
    let replayed: Bool
    let lots: [Lot]
    let parent: ParentSummary
}

nonisolated struct History: Codable, Hashable {
    var events: [StockEvent]
    var nextBefore: UUID?
}

nonisolated struct BarcodeLookup: Codable, Hashable {
    enum Status: String, Codable {
        case known, found, notFound = "not_found", shopInternal = "shop_internal", unavailable
    }

    /// In the server's normal form. Use this one from here on.
    let code: String
    let status: Status
    let itemsPerScan: Int
    let product: Product?
    let info: ProductInfo?
    let suggestedParent: ParentRef?
}

nonisolated struct InboxItem: Codable, Hashable, Identifiable {
    let id: UUID
    let code: String
    let scans: Int
    let locationId: UUID?
    let expiresOn: LocalDate?
    let info: ProductInfo?
    let userName: String
    let createdAt: Date
}

nonisolated struct InboxCreate: Codable, Hashable {
    let id: UUID
    var code: String
    var scans: Int
    var locationId: UUID?
    var expiresOn: LocalDate?
}

nonisolated struct InboxResolve: Codable, Hashable {
    let eventId: UUID
    var productId: UUID
    var locationId: UUID
    var expiresOn: LocalDate?
    /// Of one item, in grams.
    var weight: Int?
}

nonisolated struct User: Codable, Hashable, Identifiable {
    let id: UUID
    var name: String
    var isAdmin: Bool
}

nonisolated struct LoginExchange: Codable, Hashable {
    let code: String
    let codeVerifier: String
}

nonisolated struct Session: Codable, Hashable {
    let token: String
    let expiresAt: Date
    let user: User
}

nonisolated struct ErrorResponse: Codable, Hashable {
    struct Detail: Codable, Hashable {
        let code: String
        let message: String
    }

    let error: Detail
}

/// The line of a receipt that an "add" puts in, see "Receipts" in `docs/design.md`.
nonisolated struct ReceiptMark: Codable, Hashable, Sendable {
    let lineId: UUID
    /// Of the whole line, in cents.
    let amount: Int
    let currency: String

    /// Of one item, not rounded to cents, so that the amount of the line can be found again.
    func price(of count: Int) -> Price? {
        guard amount > 0, count > 0 else { return nil }
        return Price(value: Double(amount) / 100 / Double(count), currency: currency)
    }
}

/// What one item cost.
nonisolated struct Price: Codable, Hashable, Sendable {
    let value: Double
    let currency: String
}

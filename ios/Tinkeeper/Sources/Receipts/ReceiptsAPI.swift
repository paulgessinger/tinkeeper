import Foundation

/// What the app asks of the server about receipts, see "Receipts" in `api/README.md`. Of its own, so that
/// ``TinkeeperAPI`` does not change; where the API at hand does not have it, the way into receipts is hidden.
nonisolated protocol ReceiptsAPI: Sendable {
    /// False for a server that is older than receipts, or cannot be asked now.
    func canReadReceipts() async -> Bool
    /// Matches the lines. The same receipt again returns the one stored, with `alreadyRead`.
    func readReceipt(_ request: ReceiptCreate) async throws -> ReceiptDetail
    /// Those with lines still to put in, newest first.
    func openReceipts() async throws -> [ReceiptSummary]
    func receipt(_ id: UUID) async throws -> ReceiptDetail
    /// Each line becomes one "add" event with its price, and is remembered for the chain.
    func putIn(_ request: ReceiptPutIn, on receiptId: UUID) async throws -> ReceiptDetail
    /// Or back, with `false`.
    func setNotFood(_ isNotFood: Bool, line lineId: UUID, on receiptId: UUID) async throws -> ReceiptDetail
}

nonisolated struct ReceiptCreate: Codable, Hashable, Sendable {
    let id: UUID
    var chain: Chain?
    var date: LocalDate?
    var time: String?
    var number: String?
    var currency: Currency
    var total: Int?
    var lines: [ReceiptLineCreate]

    init(id: UUID = UUID(), _ receipt: Receipt) {
        self.id = id
        chain = receipt.chain
        date = receipt.date
        time = receipt.time
        number = receipt.number
        currency = receipt.currency
        total = receipt.total
        lines = receipt.lines.map { ReceiptLineCreate(id: UUID(), line: $0) }
    }
}

nonisolated struct ReceiptLineCreate: Codable, Hashable, Sendable {
    let id: UUID
    var kind: ReceiptLine.Kind
    var text: String
    var amount: Int
    var count: Int
    var countFromDeposit: Bool
    var unitPrice: Int?
    var grams: Int?
    var deposit: Int
    var discount: Int

    init(id: UUID, line: ReceiptLine) {
        self.id = id
        kind = line.kind
        text = line.text
        amount = line.amount
        count = line.count
        countFromDeposit = line.countFromDeposit
        unitPrice = line.unitPrice
        grams = line.grams
        deposit = line.deposit
        discount = line.discount
    }
}

nonisolated struct ReceiptDetail: Codable, Hashable, Sendable, Identifiable {
    let id: UUID
    var chain: Chain?
    var date: LocalDate?
    var time: String?
    var number: String?
    var currency: Currency
    var total: Int?
    var alreadyRead: Bool
    var addsUp: Bool?
    var lines: [ReceiptLineDetail]

    var items: [ReceiptLineDetail] { lines.filter { $0.kind == .item } }
}

nonisolated enum MatchLevel: String, Codable, Sendable {
    case sure, likely, guess, unknown

    /// Ticked to be put in at once.
    var isTicked: Bool { self == .sure || self == .likely }
}

nonisolated enum ReceiptLineState: String, Codable, Sendable {
    case putIn = "put_in"
    case notFood = "not_food"
}

nonisolated struct ReceiptLineDetail: Codable, Hashable, Sendable, Identifiable {
    let id: UUID
    var kind: ReceiptLine.Kind
    var text: String
    var amount: Int
    var count: Int
    var countFromDeposit: Bool
    var unitPrice: Int?
    var grams: Int?
    var deposit: Int
    var discount: Int
    /// Nil while open. "Later" leaves it so.
    var state: ReceiptLineState?
    var level: MatchLevel?
    /// Best first, at most three.
    var candidates: [ReceiptCandidate]
    var productId: UUID?
    var eventId: UUID?
}

/// One of the household's products, or one of Open Food Facts that would be new.
nonisolated struct ReceiptCandidate: Codable, Hashable, Sendable {
    var product: Product?
    var found: FoundProduct?

    var isWithoutBarcode: Bool { found?.withoutBarcode == true }
}

/// New for the household: from Open Food Facts, or a barcode that was scanned.
nonisolated struct FoundProduct: Codable, Hashable, Sendable {
    var code: String
    var info: ProductInfo
    var suggestedParent: ParentRef?
    /// Its barcode only means something in one shop, so the server creates the product without it. Nil from older servers.
    var withoutBarcode: Bool?
}

nonisolated struct ReceiptPutIn: Codable, Hashable, Sendable {
    var lines: [Line]

    /// With `code` and `parentId`, the product is new and is created with `productId`.
    nonisolated struct Line: Codable, Hashable, Sendable {
        var lineId: UUID
        var eventId: UUID
        var productId: UUID
        var code: String?
        var parentId: UUID?
        var locationId: UUID
        var count: Int
        /// Of one item, in grams.
        var weight: Int?
        var expiresOn: LocalDate?
    }
}

/// A receipt with lines still to put in.
nonisolated struct ReceiptSummary: Codable, Hashable, Sendable, Identifiable {
    let id: UUID
    var chain: Chain?
    var date: LocalDate?
    var time: String?
    var openCount: Int
    var createdAt: Date
}

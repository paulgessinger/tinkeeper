import Foundation

/// What was read from a photo of a receipt, see "Receipts" in `docs/design.md`. The server gets
/// this, never the picture.
nonisolated struct Receipt: Codable, Hashable, Sendable {
    /// `nil` if the parser did not recognize it; the general rules were used then.
    var chain: Chain?
    var date: LocalDate?
    /// "14:42", as printed.
    var time: String?
    /// What tells this receipt apart from others of the same shop and day.
    var number: String?
    var currency: Currency
    var lines: [ReceiptLine]
    /// In cents, as printed after "SUMME" or the like.
    var total: Int?

    /// All amounts together, also deposit and bags, as the total counts them.
    var sum: Int { lines.reduce(0) { $0 + $1.amount + $1.deposit } }

    /// If not, a line was probably missed or misread.
    var addsUp: Bool? { total.map { $0 == sum } }

    /// The lines that are put in: not deposit, bags or returned bottles.
    var items: [ReceiptLine] { lines.filter { $0.kind == .item } }
}

/// The names are the same in every language.
nonisolated enum Chain: String, Codable, CaseIterable, Sendable {
    case rewe = #"REWE"#
    case lidl = #"Lidl"#
    case aldi = #"Aldi"#
    case edeka = #"Edeka"#
    case penny = #"Penny"#
    case netto = #"Netto"#
    case kaufland = #"Kaufland"#
    case migros = #"Migros"#
    case coop = #"Coop"#
    case denner = #"Denner"#
    case carrefour = #"Carrefour"#
    case spar = #"Spar"#
    case billa = #"Billa"#
    case hofer = #"Hofer"#
}

nonisolated enum Currency: String, Codable, Sendable {
    case euro = #"EUR"#
    case franc = #"CHF"#
}

nonisolated struct ReceiptLine: Codable, Hashable, Sendable {
    nonisolated enum Kind: String, Codable, Sendable {
        case item
        /// Deposit that does not follow an item, and returned bottles.
        case deposit
        case bag
    }

    var kind: Kind
    /// As printed, without the amount.
    var text: String
    /// In cents, after discounts. Without deposit.
    var amount: Int
    var count: Int = 1
    /// The count was guessed from the deposit, as the line does not say it.
    var countFromDeposit = false
    /// In cents, if the receipt says it.
    var unitPrice: Int?
    /// Of weighed food, only if weight × price per kilo = amount.
    var grams: Int?
    /// Deposit printed right after the item, in cents. Counts how many bottles there were.
    var deposit: Int = 0
    /// Taken off already, in cents.
    var discount: Int = 0
}

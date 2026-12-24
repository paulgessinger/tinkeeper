import Foundation

/// Turns the recognized lines of a receipt into a `Receipt`. Pure, so that it can be tested on text.
///
/// The general rules work for most chains. What a chain does differently is in `ChainRules`. So
/// far only REWE was tried on real receipts; the others use the general rules.
nonisolated enum ReceiptParser {
    static func parse(_ lines: [String]) -> Receipt {
        let lines = lines.map(normalized).filter { !$0.isEmpty }
        let totalAt = lines.firstIndex { isTotal($0) }
        let chain = findChain(lines, totalAt: totalAt)
        let rules = ChainRules(chain)
        let currency: Currency = lines.contains { $0.contains("CHF") } ? .franc : .euro
        let total = totalAt.flatMap { amount(at: $0, in: lines) }
        var receipt = Receipt(chain: chain, currency: currency, lines: [], total: total)

        var pending: [Detail] = []
        for line in lines[..<(totalAt ?? lines.endIndex)] {
            if let detail = Detail(line) {
                if let last = receipt.lines.indices.last, detail.fits(receipt.lines[last]) {
                    detail.apply(to: &receipt.lines[last])
                } else {
                    // Some chains print it before the item.
                    pending.append(detail)
                }
                continue
            }
            guard let (text, cents) = priced(line) else { continue }
            if isDeposit(text) {
                if cents > 0, let last = receipt.lines.indices.last, receipt.lines[last].kind == .item,
                   receipt.lines[last].deposit == 0 {
                    receipt.lines[last].deposit = cents
                } else {
                    receipt.lines.append(ReceiptLine(kind: .deposit, text: text, amount: cents))
                }
            } else if cents < 0 || isDiscount(text) {
                if let last = receipt.lines.indices.last {
                    receipt.lines[last].amount -= abs(cents)
                    receipt.lines[last].discount += abs(cents)
                }
            } else {
                var item = ReceiptLine(kind: isBag(text) ? .bag : .item, text: text, amount: cents)
                if let index = pending.firstIndex(where: { $0.fits(item) }) {
                    pending.remove(at: index).apply(to: &item)
                }
                pending.removeAll()
                receipt.lines.append(item)
            }
        }

        for index in receipt.lines.indices where receipt.lines[index].kind == .item {
            countBottles(&receipt.lines[index])
        }

        let after = lines[(totalAt ?? lines.startIndex)...]
        receipt.date = after.lazy.compactMap(findDate).first ?? lines.lazy.compactMap(findDate).first
        receipt.time = after.lazy.compactMap(findTime).first ?? lines.lazy.compactMap(findTime).first
        receipt.number = lines.lazy.compactMap(rules.number).first
        return receipt
    }

    /// Deposit per bottle, as it is most often: one-way, returnable plastic, returnable glass. In cents.
    static let depositPerBottle = [25, 15, 8]

    /// `PFAND 0,48` after a drink without a count is most likely six bottles.
    private static func countBottles(_ line: inout ReceiptLine) {
        guard line.deposit > 0, line.count == 1, line.grams == nil,
              let each = depositPerBottle.first(where: { line.deposit % $0 == 0 }), line.deposit / each > 1 else { return }
        line.count = line.deposit / each
        line.countFromDeposit = true
    }

    // MARK: Lines

    /// One space between words, and characters of full width as ordinary ones: recognition
    /// sometimes reads a colon as "：". It also reads a tax letter as the Cyrillic "А", which
    /// looks the same, so capitals that look Latin are made Latin.
    private static func normalized(_ line: String) -> String {
        String(line.precomposedStringWithCompatibilityMapping.map { lookalikes[$0] ?? $0 })
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static let lookalikes: [Character: Character] = Dictionary(uniqueKeysWithValues: zip(
        "АВСЕНКМОРТХΑΒΕΖΗΙΚΜΝΟΡΤΥΧ", "ABCEHKMOPTXABEZHIKMNOPTYX"))

    /// The text and the amount of a line that ends in a price, maybe followed by a tax letter
    /// and a star: `GOESS.RADL.0,00 6,39 A`, `PFAND 0,48 EUR 0,48 A *`, `Rabatt -0,50 B`.
    private static let price = Pattern(#"^(.*?[^\d\s,.-].*?)\s+(-?)\s?(\d{1,4}[.,]\d{2})(-?)(?:\s*(?:EUR|CHF|€))?(?:\s+[A-Z0-9]{1,2})?(?:\s*\*)?$"#)

    private static func priced(_ line: String) -> (String, Int)? {
        guard let parts = price.first(line)?.parts, let text = parts[1], let digits = parts[3],
              let cents = cents(digits) else { return nil }
        let isNegative = parts[2] == "-" || parts[4] == "-"
        return (text.trimmingCharacters(in: .whitespaces), isNegative ? -cents : cents)
    }

    static func cents(_ text: String) -> Int? {
        let digits = text.replacingOccurrences(of: ",", with: ".")
        guard let value = Decimal(string: digits, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        return NSDecimalNumber(decimal: value * 100).intValue
    }

    private static func amount(at index: Int, in lines: [String]) -> Int? {
        let amounts = Pattern(#"(\d{1,5}[.,]\d{2})\s*$"#)
        for line in lines[index...].prefix(2) {
            if let digits = amounts.first(line)?.parts[1], let cents = cents(digits) { return cents }
        }
        return nil
    }

    private static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static func isTotal(_ line: String) -> Bool {
        Pattern(#"^(summe|total|zu zahlen|gesamtsumme|gesamt|a payer|totale)\b"#).matches(folded(line))
    }

    private static func isDeposit(_ text: String) -> Bool {
        Pattern(#"\b(pfand|leergut|depot|mehrweg|einweg)"#).matches(folded(text))
    }

    private static func isDiscount(_ text: String) -> Bool {
        Pattern(#"\b(rabatt|preisvorteil|nachlass|coupon|aktion|reduziert|remise|sconto)"#).matches(folded(text))
    }

    private static func isBag(_ text: String) -> Bool {
        Pattern(#"\b(tragetasche|tragetuete|tragetute|einkaufstasche|papiertasche|tasche|tuete|tute|beutel|sac cabas)\b"#)
            .matches(folded(text))
    }

    // MARK: Header and end

    /// In the header or after the total, not among the items, where it can be a brand.
    private static func findChain(_ lines: [String], totalAt: Int?) -> Chain? {
        // "R E W E" at the top, "REWE Markt GmbH" at the end.
        let items = lines.firstIndex { priced($0) != nil } ?? lines.endIndex
        let header = lines.prefix(min(6, items)).flatMap { [folded($0), folded($0).filter { !$0.isWhitespace }] }
        let end = totalAt.map { lines[$0...].map(folded) } ?? []
        for line in header + end {
            for chain in Chain.allCases where Pattern(#"\b\#(folded(chain.rawValue))\b"#).matches(line) {
                return chain
            }
        }
        return nil
    }

    private static func findDate(_ line: String) -> LocalDate? {
        guard let parts = Pattern(#"(?<!\d)(\d{2})\.(\d{2})\.(\d{4}|\d{2})(?!\d)"#).first(line)?.parts,
              let day = parts[1].flatMap({ Int($0) }), let month = parts[2].flatMap({ Int($0) }),
              var year = parts[3].flatMap({ Int($0) }) else { return nil }
        if year < 100 { year += 2000 }
        return LocalDate(String(format: "%04d-%02d-%02d", year, month, day))
    }

    private static func findTime(_ line: String) -> String? {
        guard let parts = Pattern(#"(?<![\d:])([01]\d|2[0-3]):([0-5]\d)(?::[0-5]\d)?(?![\d:])"#).first(line)?.parts,
              let hours = parts[1], let minutes = parts[2] else { return nil }
        return "\(hours):\(minutes)"
    }
}

/// A line under or above an item that says how many there were or what they weighed.
private nonisolated struct Detail {
    var count: Int?
    var unitPrice: Int
    var grams: Int?

    /// `2 Stk x 1,29`, `2 x 1,29`, `1,236 kg x 1,99 EUR/kg`.
    init?(_ line: String) {
        if let parts = Pattern(#"^(\d{1,3})\s*(?:Stk|St|Stück|pcs|x)?\.?\s*[xX*×]\s*(\d{1,4}[.,]\d{2})(?:\s*(?:EUR|CHF|€))?$"#).first(line)?.parts,
           let count = parts[1].flatMap({ Int($0) }), let price = parts[2].flatMap(ReceiptParser.cents) {
            self.count = count
            unitPrice = price
        } else if let parts = Pattern(#"^(\d{1,3}[.,]\d{3})\s*kg\s*[xX*×]\s*(\d{1,4}[.,]\d{2})\s*(?:EUR|CHF|€)?\s*/\s*kg$"#).first(line)?.parts,
                  let grams = parts[1].flatMap(Self.grams), grams > 0,
                  let price = parts[2].flatMap(ReceiptParser.cents) {
            self.grams = grams
            unitPrice = price
        } else {
            return nil
        }
    }

    private static func grams(_ kilos: String) -> Int? {
        Decimal(string: kilos.replacingOccurrences(of: ",", with: "."), locale: Locale(identifier: "en_US_POSIX"))
            .map { NSDecimalNumber(decimal: $0 * 1000).intValue }
    }

    /// The amount is count × price, or weight × price per kilo, rounded to the cent.
    func fits(_ line: ReceiptLine) -> Bool {
        guard line.kind == .item, line.count == 1, line.grams == nil else { return false }
        let expected = expectedAmount
        return abs(line.amount + line.discount - expected) <= 1
    }

    private var expectedAmount: Int {
        if let grams { return Int((Double(grams) * Double(unitPrice) / 1000).rounded()) }
        return (count ?? 1) * unitPrice
    }

    func apply(to line: inout ReceiptLine) {
        if let count { line.count = count }
        line.unitPrice = unitPrice
        line.grams = grams
    }
}

/// What a chain prints differently.
private nonisolated struct ChainRules {
    let chain: Chain?

    init(_ chain: Chain?) { self.chain = chain }

    /// The number of the receipt, not of the card payment.
    func number(_ line: String) -> String? {
        let labels = switch chain {
        // REWE prints "Beleg-Nr." for the card and "Bon-Nr.:5107" for the receipt.
        case .rewe: #"Bon-Nr"#
        default: #"Bon-Nr|Bonnr|Bon Nr|Beleg-Nr|Belegnr|Bonnummer|Belegnummer|Ticket|Beleg"#
        }
        return Pattern(#"(?i)(?:\#(labels))\.?\s*:?\s*(\d{2,})"#).first(line)?.parts[1]
    }
}

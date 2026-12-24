import Foundation

/// What the labels say that shops print for weighed food. Weights in grams, prices in cents.
///
/// A weight is only used if something else on the label agrees with it. The rules were tried on photos of 201 such
/// labels, see `tools/label-reading`, which uses this file.
nonisolated struct ShopLabel: Codable, Equatable {
    enum Check: String, Codable {
        /// Weight × price per kilo = price, all three printed.
        case product
        /// The barcode contains the printed weight.
        case barcodeWeight
        /// Weight × price per kilo = the price in the barcode.
        case barcodePrice
    }

    var weight: Int?
    var pricePerKilo: Int?
    var price: Int?
    /// Empty if nothing confirms the weight. It is then only a guess and must not be used.
    var checks: [Check] = []

    var confirmedWeight: Int? { checks.isEmpty ? nil : weight }

    /// `barcode` is the one that was scanned, which may be on the other side of the package.
    init(lines: [String], barcode: String?) {
        self = Self.find(in: Numbers(lines: lines), barcode: barcode)
    }

    private init(weight: Int? = nil, pricePerKilo: Int? = nil, price: Int? = nil, checks: [Check] = []) {
        self.weight = weight
        self.pricePerKilo = pricePerKilo
        self.price = price
        self.checks = checks
    }

    // MARK: Weight

    private static func find(in numbers: Numbers, barcode: String?) -> ShopLabel {
        let digits = (barcode ?? "").compactMap(\.wholeNumberValue)
        let coded = digits.count == 13 && digits[0] == 2 ? digits[7..<12].reduce(0) { $0 * 10 + $1 } : 0
        // French shops still print prices in francs in the barcode.
        let codedPrices = coded == 0 ? [] : [Double(coded), Double(coded % 10000), Double(coded) / 6.55957]

        var found: [(label: ShopLabel, score: Int)] = []
        for weight in numbers.weights + numbers.bareNumbers where weight.value >= 10 {
            let isBare = numbers.bareNumbers.contains(weight)
            let isCoded = !isBare && coded > 0 && (weight.value == coded || weight.value == coded % 10000)
            if isCoded { found.append((ShopLabel(weight: weight.value, checks: [.barcodeWeight]), 4)) }
            for perKilo in numbers.pricesPerKilo where perKilo.value >= 50 {
                let expected = Double(weight.value * perKilo.value) / 1000
                /// Swiss prices are rounded to 5 centimes. If the country is not known, it has to be the price
                /// in the barcode, too.
                func agrees(_ price: Double, isSwiss: Bool) -> Bool {
                    abs(price - expected) <= (isSwiss && Int(price.rounded()) % 5 == 0 ? 2.6 : 0.51)
                }
                var label = ShopLabel(weight: weight.value, pricePerKilo: perKilo.value)
                var score = (weight.hasUnit ? 1 : 0) + (perKilo.hasUnit ? 1 : 0)
                if isCoded { label.checks.append(.barcodeWeight); score += 3 }
                let price = numbers.prices.first { price in
                    price != perKilo && agrees(
                        Double(price.value), isSwiss: numbers.isSwiss || codedPrices.contains(Double(price.value)))
                }
                if let price {
                    label.checks.append(.product)
                    label.price = price.value
                    score += 3
                }
                if codedPrices.contains(where: {
                    $0 > 0 && agrees($0, isSwiss: numbers.isSwiss || price.map { Double($0.value) } == $0)
                }) {
                    label.checks.append(.barcodePrice)
                    if label.price == nil { label.price = Int(expected.rounded()) }
                    score += 3
                }
                // A number without a unit needs more to be taken for a weight.
                let needed = isBare ? 2 : 1
                if label.checks.count(where: { $0 != .barcodeWeight }) >= needed { found.append((label, score)) }
            }
        }
        if let best = found.max(by: { $0.score < $1.score }) {
            // Two weights that are equally likely are none.
            return Set(found.filter { $0.score == best.score }.map(\.label.weight)).count == 1 ? best.label : ShopLabel()
        }

        // Nothing agrees. This only helps to find out where reading fails.
        let price = numbers.prices.first { price in codedPrices.contains { abs($0 - Double(price.value)) <= 0.51 } }
        return ShopLabel(
            weight: (numbers.weights.first(where: \.hasUnit) ?? numbers.weights.first)?.value,
            pricePerKilo: numbers.pricesPerKilo.first(where: \.hasUnit)?.value, price: price?.value)
    }

    // MARK: Expiry date

    /// The latest date on the label, as the others say when it was packed and until when it may be sold.
    /// Less strict than ``PrintedDate``, because it can still be changed in the form it is used for.
    static func expiry(in lines: [String], today: LocalDate) -> LocalDate? {
        let days = days(in: lines, near: today)
        // Today alone is the day it was packed, and the other date was not read.
        if let last = days.max(), last > today || last == today && days.count > 1 { return last }
        // Other ways to write a date, such as "27 DEZ 26".
        return PrintedDate.find(in: lines, today: today).flatMap { $0 > today ? $0 : nil }
    }

    /// If all of them have passed. One alone may be the day it was packed.
    static func passedExpiry(in lines: [String], today: LocalDate) -> LocalDate? {
        let days = days(in: lines, near: today)
        return days.count > 1 ? days.max().flatMap { $0 < today ? $0 : nil } : nil
    }

    private static let day = Pattern(#"(?<!\d)(\d{1,2})\s?[./-]\s?(\d{1,2})\s?[./-]\s?(20\d\d|\d\d)(?!\d)"#)

    private static func days(in lines: [String], near today: LocalDate) -> Set<LocalDate> {
        var days: Set<LocalDate> = []
        for var line in lines {
            day.take(from: &line) { parts, _ in
                guard let day = parts[1].flatMap({ Int($0) }), let month = parts[2].flatMap({ Int($0) }),
                      let year = parts[3].flatMap({ Int($0) }) else { return }
                let text = String(format: "%04d-%02d-%02d", year < 100 ? 2000 + year : year, month, day)
                if let day = LocalDate(text), abs(day.year - today.year) <= 2 { days.insert(day) }
            }
        }
        return days
    }
}

/// Numbers found in the recognised lines, by what they can be.
private nonisolated struct Numbers {
    struct Number: Hashable {
        var value: Int
        /// It is printed with its unit: "kg", "/kg", "€".
        var hasUnit: Bool
        var line: Int
        var offset: Int
    }

    private(set) var weights: [Number] = []
    /// Only a weight if everything else agrees.
    private(set) var bareNumbers: [Number] = []
    private(set) var prices: [Number] = []
    private(set) var pricesPerKilo: [Number] = []
    private(set) var isSwiss = false

    private static let date = Pattern(#"\d{1,2}\s?[./-]\s?\d{1,2}\s?[./-]\s?\d{2,4}"#)
    private static let swiss = Pattern(#"\bCHF\b|\bFR\b|MIGROS|SUISSE|SCHWEIZ"#)
    private static let kilograms = Pattern(#"(?<![\d.,])(\d{1,2})\s?[.,:]\s?(\d{3})(?!\d|[.,]\d)(\s?K\s?[G69Q])?"#)
    private static let grams = Pattern(#"(?<![\d.,<])(\d{2,4})\s?GR?(?![A-Z\d])"#)
    private static let money = Pattern(
        #"(?<![\d.,])(\d{1,3})\s?[.,]\s?(\d{2})(?!\d|[.,]\d|\s?(?:G|%|KJ|KCAL|MG)(?![A-Z]))\s?(€|EUR|CHF|FR)?\.?\s?(/\s?K[G69Q])?"#)
    /// Grams whose unit was not read or stands elsewhere.
    private static let bare = Pattern(#"^\s*(\d{2,4})\s*$"#)

    init(lines: [String]) {
        for (index, line) in lines.map(ShopLabel.tidied).enumerated() {
            if Self.swiss.matches(line) { isSwiss = true }
            var rest = Self.date.replace(line, with: "#")
            func number(_ parts: [String?], _ part: Int) -> Int { parts[part].flatMap { Int($0) } ?? 0 }
            Self.kilograms.take(from: &rest) { parts, offset in
                weights.append(.init(
                    value: number(parts, 1) * 1000 + number(parts, 2), hasUnit: parts[3] != nil, line: index, offset: offset))
            }
            Self.grams.take(from: &rest) { parts, offset in
                // Nutrition facts are also in grams, but have a decimal or are small.
                let value = number(parts, 1)
                guard value >= 40, value != 100 else { return }
                weights.append(.init(value: value, hasUnit: true, line: index, offset: offset))
            }
            Self.money.take(from: &rest) { parts, offset in
                let number = Number(
                    value: number(parts, 1) * 100 + number(parts, 2), hasUnit: parts[3] != nil || parts[4] != nil,
                    line: index, offset: offset)
                pricesPerKilo.append(number)
                if parts[4] == nil { prices.append(number) }
            }
            Self.bare.take(from: &rest) { parts, offset in
                bareNumbers.append(.init(value: number(parts, 1), hasUnit: false, line: index, offset: offset))
            }
        }
    }
}

nonisolated extension ShopLabel {
    private static let zeros = Pattern(
        #"(?<![A-Z])[OQD](?=\s?[.,]\s?\d)|(?<=\d)[OQ](?=\d|\b)|(?<=\d[.,])[OQ](?=\d|\b)"#)
    private static let ones = Pattern(#"(?<=\d)[IL|](?=\d)|(?<=\d[.,])[IL|](?=\d)|(?<![A-Z])[IL|](?=[.,]\d{3})"#)

    /// Capitals without accents, and digits where letters were read among them.
    static func tidied(_ line: String) -> String {
        let line = line.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil).uppercased()
        return ones.replace(zeros.replace(line, with: "0"), with: "1")
    }
}

/// Puts the readings of one label together. A weight or date counts once two of them agree.
nonisolated struct LabelVote {
    struct Found: Equatable {
        /// Of the item, in grams.
        var weight: Int?
        var expiresOn: LocalDate?
        /// To be offered, as with ``PrintedDate/findPassed(in:today:)``.
        var passedOn: LocalDate?
        /// The lines of the best reading, which may contain the name.
        var text: [String] = []
    }

    /// By how much the picture is turned before it is read. Labels stick on packages in all directions, and what cannot
    /// be read one way sometimes can another way.
    enum Turn: Int { case none = 0, right = 90, half = 180, left = 270 }

    private static let turns: [Turn] = [.none, .right, .none, .left, .none, .half]

    private(set) var found = Found()
    private var weights: [Int: Int] = [:]
    private var dates: [LocalDate: Int] = [:]
    private var passed: [LocalDate: Int] = [:]
    private var textHasWeight = false
    private var step = 0

    /// For the next picture.
    var turn: Turn { Self.turns[step % Self.turns.count] }

    mutating func add(_ lines: [String], barcode: String, today: LocalDate) -> Found {
        let weight = ShopLabel(lines: lines, barcode: barcode).confirmedWeight
        let date = ShopLabel.expiry(in: lines, today: today)
        // Stays with a direction only while it brings what is still missing.
        let helps = found.weight == nil ? weight != nil : date != nil
        if !helps { step += 1 }

        if let weight {
            weights[weight, default: 0] += 1
            if found.weight == nil { found.weight = winner(weights) }
        }
        if let date {
            dates[date, default: 0] += 1
            // A later one replaces it: only the day until which it may be sold was visible before.
            if dates[date, default: 0] >= 2, found.expiresOn.map({ date > $0 }) ?? true { found.expiresOn = date }
        } else if let date = ShopLabel.passedExpiry(in: lines, today: today) {
            passed[date, default: 0] += 1
            found.passedOn = winner(passed)
        }
        let hasWeight = weight != nil
        if hasWeight && !textHasWeight || hasWeight == textHasWeight && lines.count > found.text.count {
            found.text = lines
            textHasWeight = hasWeight
        }
        return found
    }

    /// Seen twice, and more often than any other.
    private func winner<Value>(_ votes: [Value: Int]) -> Value? {
        guard let best = votes.max(by: { $0.value < $1.value }), best.value >= 2,
              votes.count(where: { $0.value == best.value }) == 1 else { return nil }
        return best.key
    }
}

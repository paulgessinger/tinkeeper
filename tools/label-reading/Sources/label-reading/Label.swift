import Foundation

/// The fields of a label printed by a shop's scale. Weights in grams, prices in cents.
struct Label: Codable {
    enum Check: String, Codable {
        /// Weight × price per kilo = price, all three printed.
        case product
        /// The barcode contains the printed weight.
        case barcodeWeight
        /// Weight × price per kilo = the price in the barcode.
        case barcodePrice
    }

    var name: String?
    var weight: Int?
    var pricePerKilo: Int?
    var price: Int?
    /// The latest date on the label. The others are when it was packed and until when it may be sold.
    var expiry: String?
    /// What the rules the app has for other packages say about the same lines.
    var expiryByApp: String?
    /// Empty if nothing confirms the weight. It is then only a guess and must not be used.
    var checks: [Check] = []

    var confirmedWeight: Int? { checks.isEmpty ? nil : weight }
}

/// Numbers found in the recognised lines, by what they can be.
struct Numbers {
    struct Number: Hashable {
        var value: Int
        /// It is printed with its unit: "kg", "/kg", "€".
        var hasUnit: Bool
        var line: Int
        var offset: Int
    }

    var weights: [Number] = []
    /// Only a weight if everything else agrees.
    var bareNumbers: [Number] = []
    var prices: [Number] = []
    var pricesPerKilo: [Number] = []
    var isSwiss = false

    private static let date = Pattern(#"\d{1,2}\s?[./-]\s?\d{1,2}\s?[./-]\s?\d{2,4}"#)
    private static let swiss = Pattern(#"\bCHF\b|\bFR\b|MIGROS|SUISSE|SCHWEIZ"#)
    private static let kilograms = Pattern(#"(?<![\d.,])(\d{1,2})\s?[.,:]\s?(\d{3})(?!\d|[.,]\d)(\s?K\s?[G69Q])?"#)
    private static let grams = Pattern(#"(?<![\d.,<])(\d{2,4})\s?GR?(?![A-Z\d])"#)
    private static let money = Pattern(
        #"(?<![\d.,])(\d{1,3})\s?[.,]\s?(\d{2})(?!\d|[.,]\d|\s?(?:G|%|KJ|KCAL|MG)(?![A-Z]))\s?(€|EUR|CHF|FR)?\.?\s?(/\s?K[G69Q])?"#)
    /// Grams whose unit was not read or stands elsewhere.
    private static let bare = Pattern(#"^\s*(\d{2,4})\s*$"#)
    private static let zeros = Pattern(
        #"(?<![A-Z])[OQD](?=\s?[.,]\s?\d)|(?<=\d)[OQ](?=\d|\b)|(?<=\d[.,])[OQ](?=\d|\b)"#)
    private static let ones = Pattern(#"(?<=\d)[IL|](?=\d)|(?<=\d[.,])[IL|](?=\d)|(?<![A-Z])[IL|](?=[.,]\d{3})"#)

    init(lines: [String]) {
        for (index, line) in lines.map(Self.tidied).enumerated() {
            if Self.swiss.matches(line) { isSwiss = true }
            var rest = Self.date.replace(line, with: "#")
            Self.kilograms.take(from: &rest) { parts, offset in
                weights.append(.init(
                    value: Int(parts[1]!)! * 1000 + Int(parts[2]!)!, hasUnit: parts[3] != nil, line: index, offset: offset))
            }
            Self.grams.take(from: &rest) { parts, offset in
                // Nutrition facts are also in grams, but have a decimal or are small.
                guard let value = Int(parts[1]!), value >= 40, value != 100 else { return }
                weights.append(.init(value: value, hasUnit: true, line: index, offset: offset))
            }
            Self.money.take(from: &rest) { parts, offset in
                let number = Number(
                    value: Int(parts[1]!)! * 100 + Int(parts[2]!)!, hasUnit: parts[3] != nil || parts[4] != nil,
                    line: index, offset: offset)
                pricesPerKilo.append(number)
                if parts[4] == nil { prices.append(number) }
            }
            Self.bare.take(from: &rest) { parts, offset in
                bareNumbers.append(.init(value: Int(parts[1]!)!, hasUnit: false, line: index, offset: offset))
            }
        }
    }

    /// Capitals without accents, and digits where letters were read among them.
    static func tidied(_ line: String) -> String {
        let line = line.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil).uppercased()
        return ones.replace(zeros.replace(line, with: "0"), with: "1")
    }
}

enum Rules {
    /// `barcode` is the one that was scanned, which may be on the other side of the package.
    static func label(from page: Page, barcode: String?) -> Label {
        let lines = page.lines.map(\.text)
        let numbers = Numbers(lines: lines)
        var label = weight(numbers, barcode: barcode)
        let days = days(in: lines)
        label.expiry = days.max()?.description
        // As if the label was scanned on the first day printed on it.
        label.expiryByApp = days.min().flatMap { PrintedDate.find(in: lines, today: $0) }?.description
        label.name = Names.find(in: page, near: numbers.weights.first { $0.value == label.weight }?.line)
        return label
    }

    static func weight(_ numbers: Numbers, barcode: String?) -> Label {
        let digits = (barcode ?? "").compactMap(\.wholeNumberValue)
        let coded = digits.count == 13 && digits[0] == 2 ? digits[7..<12].reduce(0) { $0 * 10 + $1 } : 0
        // French shops still print prices in francs in the barcode.
        let codedPrices = coded == 0 ? [] : [Double(coded), Double(coded % 10000), Double(coded) / 6.55957]

        struct Found { var label: Label; var score: Int }
        var found: [Found] = []
        for weight in numbers.weights + numbers.bareNumbers where weight.value >= 10 {
            let isBare = numbers.bareNumbers.contains(weight)
            let isCoded = !isBare && coded > 0 && (weight.value == coded || weight.value == coded % 10000)
            if isCoded {
                found.append(.init(label: .init(weight: weight.value, checks: [.barcodeWeight]), score: 4))
            }
            for perKilo in numbers.pricesPerKilo where perKilo.value >= 50 {
                let expected = Double(weight.value * perKilo.value) / 1000
                /// Swiss prices are rounded to 5 centimes. If the country is not known, it has to be the price
                /// in the barcode, too.
                func agrees(_ price: Double, isSwiss: Bool) -> Bool {
                    abs(price - expected) <= (isSwiss && Int(price.rounded()) % 5 == 0 ? 2.6 : 0.51)
                }
                var label = Label(weight: weight.value, pricePerKilo: perKilo.value)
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
                let needed = isBare ? 2 : 1
                if label.checks.count(where: { $0 != .barcodeWeight }) >= needed {
                    found.append(.init(label: label, score: score))
                }
            }
        }
        if let best = found.max(by: { $0.score < $1.score }) {
            // Two weights that are equally likely are none.
            if Set(found.filter { $0.score == best.score }.map(\.label.weight)).count == 1 { return best.label }
            return Label()
        }

        // Nothing agrees. The weight is a guess, only used to find out where reading fails.
        let price = numbers.prices.first { price in codedPrices.contains { abs($0 - Double(price.value)) <= 0.51 } }
        return Label(
            weight: (numbers.weights.first(where: \.hasUnit) ?? numbers.weights.first)?.value,
            pricePerKilo: numbers.pricesPerKilo.first(where: \.hasUnit)?.value, price: price?.value)
    }

    private static let day = Pattern(#"(?<!\d)(\d{1,2})\s?[./-]\s?(\d{1,2})\s?[./-]\s?(20\d\d|\d\d)(?!\d)"#)

    static func days(in lines: [String]) -> [LocalDate] {
        var days: [LocalDate] = []
        for var line in lines {
            day.take(from: &line) { parts, _ in
                let year = Int(parts[3]!)!
                let text = String(
                    format: "%04d-%02d-%02d", year < 100 ? 2000 + year : year, Int(parts[2]!)!, Int(parts[1]!)!)
                if let day = LocalDate(text), (2010...2030).contains(day.year) { days.append(day) }
            }
        }
        return days
    }
}

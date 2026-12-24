import Foundation

/// What the rules of the app find on one picture of a label.
struct RulesAnswer: Encodable {
    private enum CodingKeys: CodingKey { case name, expiry, expiryByPrintedDate }

    let label: ShopLabel
    let name: String?
    let expiry: String?
    /// What the rules for other packages say about the same lines.
    let expiryByPrintedDate: String?

    init(_ page: Page, barcode: String?) {
        let lines = page.lines.map(\.text)
        label = ShopLabel(lines: lines, barcode: barcode)
        // As if it was scanned on the first day printed on it, or some days before that if there is only one.
        let days = Set(lines.flatMap(Self.days)).sorted()
        let today = days.first.map { days.count > 1 ? $0 : LocalDate($0.date.addingTimeInterval(-3 * 24 * 3600)) }
        expiry = today.flatMap { ShopLabel.expiry(in: lines, today: $0) }?.description
        expiryByPrintedDate = today.flatMap { PrintedDate.find(in: lines, today: $0) }?.description
        let line = label.weight.flatMap { weight in
            lines.firstIndex { ShopLabel(lines: [$0], barcode: nil).weight == weight }
        }
        name = Names.find(in: page, near: line)
    }

    private static let day = Pattern(#"(?<!\d)(\d{1,2})\s?[./-]\s?(\d{1,2})\s?[./-]\s?(20\d\d|\d\d)(?!\d)"#)

    private static func days(in line: String) -> [LocalDate] {
        var days: [LocalDate] = [], line = line
        day.take(from: &line) { parts, _ in
            let numbers = parts.dropFirst().map { Int($0 ?? "") ?? 0 }
            let year = numbers[2] < 100 ? 2000 + numbers[2] : numbers[2]
            if let day = LocalDate(String(format: "%04d-%02d-%02d", year, numbers[1], numbers[0])),
               (2010...2030).contains(day.year) { days.append(day) }
        }
        return days
    }

    func encode(to encoder: any Encoder) throws {
        try label.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encodeIfPresent(expiry, forKey: .expiry)
        try container.encodeIfPresent(expiryByPrintedDate, forKey: .expiryByPrintedDate)
    }
}

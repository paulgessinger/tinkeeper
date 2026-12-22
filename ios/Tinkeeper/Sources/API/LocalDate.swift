import Foundation

/// A calendar day without a time or time zone, such as an expiry date.
nonisolated struct LocalDate: Hashable, Comparable, Codable, CustomStringConvertible {
    let year: Int
    let month: Int
    let day: Int

    init(_ date: Date, calendar: Calendar = .current) {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let parts = gregorian.dateComponents([.year, .month, .day], from: date)
        (year, month, day) = (parts.year!, parts.month!, parts.day!)
    }

    init?(_ text: String) {
        guard let match = text.wholeMatch(of: /(\d{4})-(\d{2})-(\d{2})/) else { return nil }
        (year, month, day) = (Int(match.1)!, Int(match.2)!, Int(match.3)!)
        guard DateComponents(year: year, month: month, day: day)
            .isValidDate(in: Calendar(identifier: .gregorian)) else { return nil }
    }

    /// Noon on that day here, for formatting and date pickers.
    var date: Date {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = .current
        return gregorian.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }

    var description: String { String(format: "%04d-%02d-%02d", year, month, day) }

    static func < (a: Self, b: Self) -> Bool {
        (a.year, a.month, a.day) < (b.year, b.month, b.day)
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let value = Self(text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a date: \(text)")
        }
        self = value
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

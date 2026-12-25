import Foundation
import TinkeeperRules

/// Finds the expiry date in text printed on a package, or typed by the user. The rules are in
/// `rules/src/dates.rs`, as the web interface has the same.
nonisolated enum PrintedDate {
    /// `lines` from top to bottom, as the text recognition delivers them.
    static func find(in lines: [String], today: LocalDate) -> LocalDate? {
        printedDate(lines: lines, today: today.description).flatMap(LocalDate.init)
    }

    /// Nil if there is also a date that lies ahead.
    static func findPassed(in lines: [String], today: LocalDate) -> LocalDate? {
        passedDate(lines: lines, today: today.description).flatMap(LocalDate.init)
    }

    /// Also takes digits alone, as the number pad has nothing else: 120327, 12032027, 0327 and 032027.
    /// Dates that have passed are allowed.
    static func typed(_ text: String, today: LocalDate) -> LocalDate? {
        typedDate(text: text, today: today.description).flatMap(LocalDate.init)
    }
}

/// A date counts once two readings in a row agree, as single ones may have wrong digits.
nonisolated struct DateVote {
    private var last: LocalDate?

    /// The date, if this reading confirms the one before. Readings without a date do not matter.
    mutating func add(_ date: LocalDate?) -> LocalDate? {
        guard let date else { return nil }
        defer { last = date }
        return date == last ? date : nil
    }

    mutating func reset() { last = nil }
}

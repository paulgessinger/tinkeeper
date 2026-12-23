import Foundation

/// Finds the expiry date in text printed on a package, or typed by the user.
///
/// A wrong date is worse than none, as it is set without asking. So a date has to lie ahead, which also
/// leaves out production dates, and if there are several, one of them has to be marked as the expiry date.
/// One that has passed is only offered.
nonisolated enum PrintedDate {
    /// `lines` from top to bottom, as the text recognition delivers them.
    static func find(in lines: [String], today: LocalDate) -> LocalDate? {
        only(in: lines, today: today) { $0 >= today && $0.year <= today.year + 10 }
    }

    /// Nil if there is also a date that lies ahead.
    static func findPassed(in lines: [String], today: LocalDate) -> LocalDate? {
        only(in: lines, today: today) { _ in true }.flatMap { $0 < today ? $0 : nil }
    }

    private static func only(in lines: [String], today: LocalDate, where isPossible: (LocalDate) -> Bool) -> LocalDate? {
        var marked: Set<LocalDate> = [], unmarked: Set<LocalDate> = []
        var follows = false
        for line in lines.map(tidied) {
            let isMarked = matches(marks, line) != nil
            for date in dates(in: line, isMarked: isMarked || follows, today: today)
            where isPossible(date) {
                if isMarked || follows { marked.insert(date) } else { unmarked.insert(date) }
            }
            // "Mindestens haltbar bis:" often stands above the date.
            follows = isMarked
        }
        let found = marked.isEmpty ? unmarked : marked
        return found.count == 1 ? found.first : nil
    }

    /// Also takes digits alone, as the number pad has nothing else: 120327, 12032027, 0327 and 032027.
    /// Dates that have passed are allowed.
    static func typed(_ text: String, today: LocalDate) -> LocalDate? {
        let text = tidied(text).trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        guard text.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            let found = Set(dates(in: text, isMarked: true, today: today))
            return found.count == 1 ? found.first : nil
        }
        let digits = text.map { $0.wholeNumberValue! }
        func number(_ range: Range<Int>) -> Int { digits[range].reduce(0) { $0 * 10 + $1 } }
        switch digits.count {
        case 4:
            return endOfMonth(number(0..<2), year: fullYear(number(2..<4)), near: today)
        case 6:
            return day(number(0..<2), number(2..<4), year: fullYear(number(4..<6)), near: today)
                ?? endOfMonth(number(0..<2), year: number(2..<6), near: today)
        case 8:
            return day(number(0..<2), number(2..<4), year: number(4..<8), near: today)
        default:
            return nil
        }
    }

    // MARK: Formats

    private static let gap = #"(?:\s?[./-]\s?|\s)"#
    private static let start = #"(?<!\d)(?<!\d[.,:/-])"#
    private static let end = #"(?!\d)(?![.,:/-]\d)"#
    private static let year = #"(20\d\d|\d\d)"#

    private static let yearFirst = regex(start + #"(20\d\d)\s?[./-]\s?(\d{1,2})\s?[./-]\s?(\d{1,2})"# + end)
    private static let dayFirst = regex(start + #"(\d{1,2})\s?[./-]\s?(\d{1,2})\s?[./-]\s?"# + year + end)
    /// Only with nothing around it, since phone and batch numbers look alike. A time may follow, also after
    /// the number of the production line, which is often read as part of it: "21 11 26 210:43".
    private static let spaced = regex(
        #"(?<!\d)(?<!\d\s)(\d\d)\s(\d\d)\s"# + year + #"(?!\d)(?!\s(?!\d?\s?\d\d?:\d\d(?!\d))\d)"#)
    private static let dayAndName = regex(start + #"(\d{1,2})[\s./-]*("# + names + #")[\s./-]*"# + year + end)
    private static let monthName = regex(#"(?<![A-Z])("# + names + #")[\s./-]*"# + year + end)
    private static let monthAndYear = regex(start + #"(\d{1,2})"# + gap + #"(20\d\d)"# + end)
    private static let shortMonth = regex(start + #"(\d\d)\s?/\s?(\d\d)"# + end)
    private static let looseMonth = regex(start + #"(\d\d)"# + gap + #"(\d\d)"# + end)
    /// "05.01.", usual on bread and eggs.
    private static let dayAndMonth = regex(start + #"(\d\d)\.\s?(\d\d)\.(?!\s?\d)"#)
    private static let looseDay = regex(start + #"(\d\d)\.\s?(\d\d)"# + end)

    private static let marks = regex(
        #"\bMHD\b|HALTBAR|VERBRAUCH|\bBIS\b|BEST BEFORE|\bBBE?\b|USE BY|\bEXP|CONSOMMER|\bDLUO\b|\bDDM\b|\bDLC\b"#)

    /// German, English and French, without accents. No other endings, or "Margarine 30" would be a date.
    private static let months: [[String]] = [
        ["JAN", "JANUAR", "JANUARY", "JANV", "JANVIER"], ["FEB", "FEBRUAR", "FEBRUARY", "FEV", "FEVR", "FEVRIER"],
        ["MAR", "MRZ", "MARZ", "MAERZ", "MARCH", "MARS"], ["APR", "APRIL", "AVR", "AVRIL"], ["MAI", "MAY"],
        ["JUN", "JUNI", "JUNE", "JUIN"], ["JUL", "JULI", "JULY", "JUIL", "JUILLET"], ["AUG", "AUGUST", "AOU", "AOUT"],
        ["SEP", "SEPT", "SEPTEMBER", "SEPTEMBRE"], ["OKT", "OCT", "OKTOBER", "OCTOBER", "OCTOBRE"],
        ["NOV", "NOVEMBER", "NOVEMBRE"], ["DEZ", "DEC", "DEZEMBER", "DECEMBER", "DECEMBRE"],
    ]
    /// The longest first, so that the short ones do not cut them off.
    private static let names = months.flatMap(\.self).sorted { $0.count > $1.count }.joined(separator: "|")

    private static func dates(in line: String, isMarked: Bool, today: LocalDate) -> [LocalDate] {
        var rest = line
        var found: [LocalDate] = []
        // What one format has matched is not read again as another.
        func take(_ regex: NSRegularExpression, _ make: ([String]) -> LocalDate?) {
            while let match = matches(regex, rest) {
                if let date = make(match.parts) { found.append(date) }
                rest.replaceSubrange(match.range, with: " # ")
            }
        }
        func month(_ text: String) -> Int { (months.firstIndex { $0.contains(text) } ?? -1) + 1 }
        func number(_ text: String) -> Int { Int(text) ?? 0 }
        func year(_ text: String) -> Int { fullYear(number(text)) }

        take(yearFirst) { day(number($0[2]), number($0[1]), year: number($0[0]), near: today) }
        take(dayFirst) { day(number($0[0]), number($0[1]), year: year($0[2]), near: today) }
        take(dayAndName) { day(number($0[0]), month($0[1]), year: year($0[2]), near: today) }
        take(spaced) { day(number($0[0]), number($0[1]), year: year($0[2]), near: today) }
        take(monthName) { endOfMonth(month($0[0]), year: year($0[1]), near: today) }
        take(monthAndYear) { endOfMonth(number($0[0]), year: number($0[1]), near: today) }
        take(shortMonth) { endOfMonth(number($0[0]), year: year($0[1]), near: today) }
        take(dayAndMonth) { nextDay(number($0[0]), number($0[1]), after: today) }
        if isMarked {
            // 05.27 is a month, 05.01 a day. No month is above 12, and no year so close is below that.
            take(looseMonth) {
                endOfMonth(number($0[0]), year: year($0[1]), near: today)
                    ?? nextDay(number($0[0]), number($0[1]), after: today)
            }
            take(looseDay) { nextDay(number($0[0]), number($0[1]), after: today) }
        }
        return found
    }

    // MARK: Helpers

    private static func fullYear(_ year: Int) -> Int { year < 100 ? 2000 + year : year }

    private static func day(_ day: Int, _ month: Int, year: Int, near today: LocalDate) -> LocalDate? {
        guard (today.year - 2...today.year + 30).contains(year) else { return nil }
        return LocalDate(String(format: "%04d-%02d-%02d", year, month, day))
    }

    /// "03/2027" is good until the end of March.
    private static func endOfMonth(_ month: Int, year: Int, near today: LocalDate) -> LocalDate? {
        for last in [31, 30, 29, 28] {
            if let date = day(last, month, year: year, near: today) { return date }
        }
        return nil
    }

    /// Without a year it can only be soon. Otherwise a date of last week would become one of next year.
    private static func nextDay(_ day: Int, _ month: Int, after today: LocalDate) -> LocalDate? {
        guard let date = [today.year, today.year + 1].lazy
            .compactMap({ Self.day(day, month, year: $0, near: today) }).first(where: { $0 >= today }),
            date.date.timeIntervalSince(today.date) < 180 * 24 * 3600 else { return nil }
        return date
    }

    /// Capitals without accents, and zeros where an O was read among digits.
    private static func tidied(_ line: String) -> String {
        let line = line.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil).uppercased()
        return zeros.stringByReplacingMatches(
            in: line, range: NSRange(line.startIndex..., in: line), withTemplate: "0")
    }

    private static let zeros = regex(#"(?<=\d)O(?=[\d./-]|$)|(?<![A-Z])O(?=\d)"#)

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern)
    }

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> (range: Range<String.Index>, parts: [String])? {
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        let parts = (1..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
        return (range, parts)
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

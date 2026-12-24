import Foundation

/// NSRegularExpression, because Swift's own does not look behind.
nonisolated struct Pattern: @unchecked Sendable {
    private let regex: NSRegularExpression

    init(_ pattern: String) { regex = try! NSRegularExpression(pattern: pattern) }

    func matches(_ text: String) -> Bool { first(text) != nil }

    func first(_ text: String) -> (range: Range<String.Index>, parts: [String?])? {
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        return (range, (0..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } })
    }

    func replace(_ text: String, with new: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: new)
    }

    /// Calls `found` for each match and blanks it out, so that no other pattern finds it again.
    func take(from text: inout String, _ found: ([String?], Int) -> Void) {
        while let match = first(text) {
            found(match.parts, text.distance(from: text.startIndex, to: match.range.lowerBound))
            text.replaceSubrange(match.range, with: String(repeating: "#", count: match.parts[0]!.count))
        }
    }
}

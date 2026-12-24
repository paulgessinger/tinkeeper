import Foundation

/// Brings what the camera or the keyboard delivers into a form the server accepts.
nonisolated enum ScannedCode {
    /// UPC-E is a short form of UPC-A. The server only knows the long form.
    /// Takes the number system and check digit too (8 digits), or only the six printed large.
    static func expandingUPCE(_ code: String) -> String? {
        guard let all = digits(code), [6, 8].contains(all.count) else { return nil }
        let system = all.count == 8 ? all[0] : 0
        guard system < 2 else { return nil }
        let d = all.count == 8 ? Array(all[1...6]) : all
        let body: [Int] = switch d[5] {
        case 0...2: [d[0], d[1], d[5], 0, 0, 0, 0, d[2], d[3], d[4]]
        case 3: [d[0], d[1], d[2], 0, 0, 0, 0, 0, d[3], d[4]]
        case 4: [d[0], d[1], d[2], d[3], 0, 0, 0, 0, 0, d[4]]
        default: [d[0], d[1], d[2], d[3], d[4], 0, 0, 0, 0, d[5]]
        }
        let long = [system] + body
        let check = checkDigit(for: long)
        // Both forms have the same check digit.
        if all.count == 8, all[7] != check { return nil }
        return (long + [check]).map(String.init).joined()
    }

    /// Nil if it cannot be a product barcode, or was mistyped.
    static func typed(_ text: String) -> String? {
        let code = text.filter { !$0.isWhitespace && $0 != "-" }
        if isValid(code) { return code }
        return expandingUPCE(code)
    }

    static func isValid(_ code: String) -> Bool {
        guard let all = digits(code), [8, 12, 13, 14].contains(all.count) else { return false }
        return checkDigit(for: all.dropLast()) == all.last
    }

    /// The form the server stores barcodes in.
    static func normalised(_ code: String) -> String {
        if code.count == 14, code.first == "0" { return String(code.dropFirst()) }
        return code.count == 12 ? "0" + code : code
    }

    /// Whether shops use it for themselves, mostly for what they weigh. The server has the same rule, but the label
    /// may be read before it has answered.
    static func isShopInternal(_ code: String) -> Bool {
        switch code.count {
        case 8: code.hasPrefix("0")
        case 13: ["2", "02", "04"].contains(where: code.hasPrefix)
        default: false
        }
    }

    private static func digits(_ code: String) -> [Int]? {
        guard code.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return code.compactMap(\.wholeNumberValue)
    }

    private static func checkDigit(for digits: some BidirectionalCollection<Int>) -> Int {
        let sum = digits.reversed().enumerated().reduce(0) { $0 + $1.element * ($1.offset.isMultiple(of: 2) ? 3 : 1) }
        return (10 - sum % 10) % 10
    }
}

/// The camera reports a barcode many times a second. One stay in view counts once.
nonisolated struct RepeatFilter {
    /// How long a barcode has to be gone before it counts again.
    var gap: Duration = .milliseconds(1500)
    private var lastSeen: [String: ContinuousClock.Instant] = [:]
    private var pausedAt: ContinuousClock.Instant?

    init(gap: Duration = .milliseconds(1500)) {
        self.gap = gap
    }

    /// Whether this sighting is a new scan. Call it for every sighting.
    mutating func isNew(_ code: String, at now: ContinuousClock.Instant) -> Bool {
        let previous = lastSeen.updateValue(now, forKey: code)
        return previous.map { now - $0 > gap } ?? true
    }

    mutating func pause(at now: ContinuousClock.Instant) {
        if pausedAt == nil { pausedAt = now }
    }

    /// Time without a camera does not count as out of view. Otherwise an item still held in front of
    /// it would be scanned again each time a sheet closes.
    mutating func resume(at now: ContinuousClock.Instant) {
        guard let pausedAt else { return }
        lastSeen = lastSeen.filter { pausedAt - $0.value <= gap }.mapValues { _ in now }
        self.pausedAt = nil
    }
}

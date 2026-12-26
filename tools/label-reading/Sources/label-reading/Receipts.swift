import CoreImage
import Foundation

/// Measures how receipts are read, on the folders that the iPhone app keeps (`ReceiptCollection.swift`).
enum Receipts {
    /// Of all receipts that have an `expected.json`.
    struct Score {
        var receipts = 0, totals = 0, headers = 0
        var expected = 0, right = 0, extra = 0
        /// Something is wrong with the lines, but they add up, so the app says nothing.
        var unnoticed = 0
    }

    /// The pictures are read again, or with `useRows` what the iPhone has recognized.
    static func measure(_ folder: URL, useRows: Bool) async throws {
        let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter(\.hasDirectoryPath).sorted { $0.lastPathComponent < $1.lastPathComponent }
        var score = Score()
        for entry in entries {
            let rows = useRows ? try savedRows(entry) : try await readRows(entry)
            guard let rows else { continue }
            let found = ReceiptParser.parse(rows)
            print("\n\(entry.lastPathComponent): \(header(found)), adds up: \(found.addsUp.map { $0 ? "yes" : "no" } ?? "?")")
            let file = entry.appending(path: "expected.json")
            guard FileManager.default.fileExists(atPath: file.path) else {
                found.lines.forEach { print("  ", describe($0)) }
                print("   (no expected.json)")
                continue
            }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            compare(found, with: try decoder.decode(Receipt.self, from: Data(contentsOf: file)), &score)
        }
        guard score.receipts > 0 else { return print("\nNothing to compare with: no folder has an expected.json.") }
        print("""

            \(score.receipts) receipts: \(score.totals) totals right, \(score.headers) with the right shop, date, time and number
            \(score.expected) items: \(score.right) right, \(score.expected - score.right) wrong or missing, \(score.extra) that are none
            \(score.unnoticed) receipts with a wrong item although they add up
            """)
    }

    private static func compare(_ found: Receipt, with expected: Receipt, _ score: inout Score) {
        score.receipts += 1
        if found.total == expected.total { score.totals += 1 }
        if header(found, total: false) == header(expected, total: false) { score.headers += 1 }
        if header(found) != header(expected) { print("   expected \(header(expected))") }
        // The same line can be there twice.
        var left = found.items
        var missing: [ReceiptLine] = []
        for item in expected.items {
            if let index = left.firstIndex(where: { isSame($0, item) }) { left.remove(at: index) } else { missing.append(item) }
        }
        missing.forEach { print("   -", describe($0)) }
        left.forEach { print("   +", describe($0)) }
        score.expected += expected.items.count
        score.right += expected.items.count - missing.count
        // One that was misread is both missing and too many. It counts once.
        score.extra += max(0, left.count - missing.count)
        if found.addsUp == true, !(missing.isEmpty && left.isEmpty) { score.unnoticed += 1 }
    }

    /// What is put in. How the count was found does not matter.
    private static func isSame(_ a: ReceiptLine, _ b: ReceiptLine) -> Bool {
        (a.text, a.amount, a.count, a.grams, a.deposit) == (b.text, b.amount, b.count, b.grams, b.deposit)
    }

    private static func readRows(_ entry: URL) async throws -> [String]? {
        let pages = try FileManager.default.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("page-") }
            .sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedAscending }
        guard !pages.isEmpty else { return nil }
        var rows: [String] = []
        for page in pages {
            guard let image = ReceiptReader.image(from: try Data(contentsOf: page)) else { throw CocoaError(.fileReadCorruptFile) }
            rows += await ReceiptReader.rows(in: image)
        }
        return rows
    }

    private static func savedRows(_ entry: URL) throws -> [String]? {
        let file = entry.appending(path: "rows.txt")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
    }

    private static func header(_ receipt: Receipt, total: Bool = true) -> String {
        var parts = [receipt.chain?.rawValue, receipt.date?.description, receipt.time, receipt.number].map { $0 ?? "?" }
        if total { parts.append(receipt.total.map { "\($0) \(receipt.currency.rawValue)" } ?? "no total") }
        return parts.joined(separator: " ")
    }

    private static func describe(_ line: ReceiptLine) -> String {
        var text = "\(line.kind.rawValue) \(line.count) x [\(line.text)] \(line.amount)"
        if let grams = line.grams { text += ", \(grams) g" }
        if line.deposit != 0 { text += ", deposit \(line.deposit)" }
        if line.discount != 0 { text += ", discount \(line.discount)" }
        return text
    }
}

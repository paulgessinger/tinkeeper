import CoreImage
import CoreTransferable
import Foundation

/// Photos of receipts together with what was found in them, to improve reading and matching later, see "Receipts" in
/// `tools/label-reading/README.md`. Only in debug builds, and only once it is turned on. They leave the phone only when
/// they are shared by hand, and stay until they are deleted by hand, also when somebody signs out.
///
/// Each photo that is read gets a folder:
/// - `page-1.jpg` and so on: the picture as it was read, without where and when it was taken
/// - `rows.txt`: what the text recognition found
/// - `receipt.json`: the ``Receipt`` the parser made of it
/// - `matched.json`: the first answer of the server. Missing if there was none
/// - `result.json`: the ``Result``, what somebody made of the lines, which is mostly the right answer
nonisolated struct ReceiptCollection: Sendable {
    /// Of the switch.
    static let key = "collectsReceipts"

    /// What was chosen for the lines, and how many were put in from the list.
    struct Result: Codable, Sendable {
        var receipt: ReceiptDetail
        /// By the id of the line. Not for those put in by scanning or without a barcode.
        var counts: [String: Int]
    }

    let directory: URL
    let isOn: Bool

    init(directory: URL = Self.directory, isOn: Bool = UserDefaults.standard.bool(forKey: Self.key)) {
        self.directory = directory
        #if DEBUG
        self.isOn = isOn
        #else
        self.isOn = false
        #endif
    }

    static let directory = URL.applicationSupportDirectory.appending(path: "receipts", directoryHint: .isDirectory)

    /// The folders, oldest first.
    var entries: [URL] {
        let found = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return (found ?? []).filter(\.hasDirectoryPath).sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Also if nothing was found, as those are the most useful. Nil if it is turned off.
    @concurrent func save(_ pages: [CIImage], rows: [String], at now: Date = .now) async throws -> URL? {
        guard isOn else { return nil }
        let time = now.formatted(.verbatim(
            "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits)-\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)",
            timeZone: .current, calendar: Calendar(identifier: .gregorian)))
        let entry = directory.appending(path: "\(time)-\(UUID().uuidString.prefix(4))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: true)
        var excluded = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)

        let context = CIContext()
        for (index, page) in pages.enumerated() {
            // The properties of a picture from the library say where it was taken.
            let picture = page.settingProperties([:])
            guard let jpeg = context.jpegRepresentation(
                of: picture, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.95])
            else { throw CocoaError(.fileWriteUnknown) }
            try jpeg.write(to: entry.appending(path: "page-\(index + 1).jpg"))
        }
        try Data(rows.joined(separator: "\n").utf8).write(to: entry.appending(path: "rows.txt"))
        try write(ReceiptParser.parse(rows), to: entry.appending(path: "receipt.json"))
        return entry
    }

    func saveMatched(_ receipt: ReceiptDetail, in entry: URL) throws {
        try write(receipt, to: entry.appending(path: "matched.json"))
    }

    /// Does nothing for a receipt whose photo was not kept. One that was read twice has two photos.
    func saveResult(_ receipt: ReceiptDetail, counts: [UUID: Int] = [:]) throws {
        guard isOn else { return }
        for entry in entries where (try? read(ReceiptDetail.self, entry.appending(path: "matched.json")))?.id == receipt.id {
            let file = entry.appending(path: "result.json")
            var all = (try? read(Result.self, file))?.counts ?? [:]
            for (line, count) in counts { all[line.uuidString] = count }
            try write(Result(receipt: receipt, counts: all), to: file)
        }
    }

    func removeAll() throws {
        for entry in entries { try FileManager.default.removeItem(at: entry) }
    }

    private func write(_ value: some Encodable, to file: URL) throws {
        let encoder = JSONEncoder.tinkeeper
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(value).write(to: file, options: .atomic)
    }

    private func read<Value: Decodable>(_ type: Value.Type, _ file: URL) throws -> Value {
        try JSONDecoder.tinkeeper.decode(type, from: Data(contentsOf: file))
    }

    /// All of it in one file, made when it is shared.
    struct Archive: Transferable {
        let directory: URL

        static var transferRepresentation: some TransferRepresentation {
            FileRepresentation(exportedContentType: .zip) { SentTransferredFile(try $0.zip()) }
        }

        func zip() throws -> URL {
            let file = URL.temporaryDirectory.appending(path: "tinkeeper-receipts.zip")
            var problem: NSError?
            var result = Swift.Result<Void, any Error> { throw CocoaError(.fileReadUnknown) }
            // Reading a folder "for uploading" makes a zip file, which is gone after this block.
            NSFileCoordinator().coordinate(readingItemAt: directory, options: .forUploading, error: &problem) { made in
                result = Swift.Result {
                    try? FileManager.default.removeItem(at: file)
                    try FileManager.default.copyItem(at: made, to: file)
                }
            }
            if let problem { throw problem }
            try result.get()
            return file
        }
    }
}

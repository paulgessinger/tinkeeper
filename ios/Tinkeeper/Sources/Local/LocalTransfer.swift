import Foundation
import SwiftUI
import TinkeeperRules
import UniformTypeIdentifiers

nonisolated enum LocalTransferError: LocalizedError, Equatable {
    case tooLarge
    case notExportFile
    case serverConnected
    case connectingInProgress

    var errorDescription: String? {
        switch self {
        case .tooLarge: String(localized: .settingsImportTooLarge)
        case .notExportFile: String(localized: .settingsImportNotFile)
        case .serverConnected: String(localized: .settingsImportNotLocal)
        case .connectingInProgress: String(localized: .settingsImportConnecting)
        }
    }
}

nonisolated struct TransferImportResult: Equatable {
    let droppedReceipts: Int
    let droppedReceiptLinks: Int

    var droppedReceiptData: Bool { droppedReceipts > 0 || droppedReceiptLinks > 0 }
}

/// An exported household on disk, ready for `.fileExporter`.
nonisolated struct HouseholdExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    let url: URL

    init(url: URL) {
        self.url = url
    }

    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.featureUnsupported)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try FileWrapper(url: url, options: .immediate)
    }
}

/// Exporting a household as one JSON file, and importing one into an empty household on this iPhone.
extension LocalAPI {
    nonisolated static let maxImportBytes = 20 * 1024 * 1024
    private static let exportEventsPage = 2000

    /// Reads an exported household file off the main actor, coordinating with file providers such as iCloud Drive
    /// and capping the read so oversized files never fill memory.
    @concurrent nonisolated static func readImportFile(at url: URL) async throws -> Data {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        var coordinatorError: NSError?
        var readResult: Result<Data, any Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinatorError) { coordinatedURL in
            readResult = Result {
                if let size = try? coordinatedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                   size > maxImportBytes
                {
                    throw LocalTransferError.tooLarge
                }
                let handle = try FileHandle(forReadingFrom: coordinatedURL)
                defer { try? handle.close() }
                let data = try handle.read(upToCount: maxImportBytes + 1) ?? Data()
                if data.count > maxImportBytes {
                    throw LocalTransferError.tooLarge
                }
                return data
            }
        }
        if let coordinatorError { throw coordinatorError }
        guard let readResult else { throw LocalTransferError.notExportFile }
        return try readResult.get()
    }

    func isEmpty() async throws -> Bool {
        try await ready()
        return try household().home.isEmpty()
    }

    /// Writes the whole household as JSON to `url`, streaming the history in parts.
    func exportHousehold(to url: URL) async throws {
        try await ready()
        let open = try household()
        let start = try Self.asking {
            try open.home.exportStart(household: "", exportedAt: time)
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        var didWrite = false
        defer {
            try? handle.close()
            if !didWrite { try? FileManager.default.removeItem(at: url) }
        }
        try handle.write(contentsOf: Data(start.utf8))
        var offset = 0
        var isFirst = true
        while true {
            let batch = try open.file.allEvents(offset: offset, limit: Self.exportEventsPage)
            if batch.isEmpty { break }
            let part = try Self.asking {
                try open.home.exportHistory(events: batch, isFirst: isFirst)
            }
            try handle.write(contentsOf: Data(part.utf8))
            isFirst = false
            offset += batch.count
            if batch.count < Self.exportEventsPage { break }
        }
        try handle.write(contentsOf: Data(exportEnd().utf8))
        didWrite = true
    }

    /// Writes the household to a temporary file that the caller cleans up once exporting finishes.
    func exportToTemporaryFile() async throws -> URL {
        Self.cleanUpTemporaryExports()
        let url = FileManager.default.temporaryDirectory
            .appending(path: "tinkeeper-export-\(UUID().uuidString.lowercased()).json")
        try await exportHousehold(to: url)
        return url
    }

    private nonisolated static func cleanUpTemporaryExports() {
        let folder = FileManager.default.temporaryDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil) else { return }
        for file in files {
            let name = file.lastPathComponent
            if name.hasPrefix("tinkeeper-export-"), name.hasSuffix(".json") {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// Imports an exported file into an empty household on this iPhone. All of it, or nothing.
    @discardableResult
    func importHousehold(from data: Data, seed: UUID = UUID()) async throws -> TransferImportResult {
        guard isAlone else { throw LocalTransferError.serverConnected }
        guard data.count <= Self.maxImportBytes else { throw LocalTransferError.tooLarge }
        guard var text = String(data: data, encoding: .utf8) else { throw LocalTransferError.notExportFile }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }

        try await ready()
        if try household().file.connection() != nil { throw LocalTransferError.connectingInProgress }
        let codes = try Self.asking { try codesInFile(file: text) }

        var newRecords: [HouseholdFile.Record] = []
        if let products {
            let file = try household().file
            for code in codes {
                if try file.record(code)?.product != nil { continue }
                if let product = await products.product(code) {
                    newRecords.append(HouseholdFile.Record(code: code, product: product, askedAt: now()))
                }
            }
        }

        let open = try household()
        if try open.file.connection() != nil { throw LocalTransferError.connectingInProgress }
        var workingHome = open.home
        if !newRecords.isEmpty {
            let rows = try newRecords.map { try openFoodFactsRow(code: $0.code, product: $0.product) }
            workingHome = try workingHome.adding(rows: rows)
        }

        let imported = try Self.asking {
            try workingHome.importFile(file: text, seed: seed, userId: open.userId, now: time)
        }

        if !imported.isRepeated {
            let nextHome = try Self.asking {
                try workingHome.after(rows: imported.rows, change: imported.change).withoutHistory()
            }
            try open.file.saveImported(
                imported.rows, records: newRecords, change: imported.change, clearsHistory: imported.clearsHistory)
            self.open?.home = nextHome
        } else if !newRecords.isEmpty {
            try open.file.save(newRecords)
            self.open?.home = workingHome
        }

        return TransferImportResult(
            droppedReceipts: Int(imported.droppedReceipts),
            droppedReceiptLinks: Int(imported.droppedReceiptLinks))
    }
}

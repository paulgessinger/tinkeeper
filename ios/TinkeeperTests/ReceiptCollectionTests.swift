import CoreImage
import Foundation
import ImageIO
import Testing
@testable import Tinkeeper

/// Keeping photos of receipts with what was found in them, in debug builds.
@Suite final class ReceiptCollectionTests {
    private let directory = URL.temporaryDirectory.appending(path: "receipts-\(UUID())", directoryHint: .isDirectory)

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func collection(isOn: Bool = true) -> ReceiptCollection {
        ReceiptCollection(directory: directory, isOn: isOn)
    }

    private func model(_ collection: ReceiptCollection) -> ReceiptModel {
        let kept = ReceiptBarcodes(defaults: UserDefaults(suiteName: "ReceiptCollectionTests.\(UUID())")!)
        return ReceiptModel(api: ExampleAPI(), kept: kept) { collection }
    }

    private func decoded<Value: Decodable>(_ type: Value.Type, _ name: String, in entry: URL) throws -> Value {
        try JSONDecoder.tinkeeper.decode(type, from: Data(contentsOf: entry.appending(path: name)))
    }

    @Test func aPhotoIsKeptWithWhatWasFoundAndChosen() async throws {
        let collection = collection()
        let model = model(collection)
        await model.read([try ReceiptParserTests.drawn()])
        try #require(model.phase == .read)
        #expect(model.problem == nil)

        let entry = try #require(collection.entries.first)
        #expect(collection.entries.count == 1)
        #expect(CIImage(contentsOf: entry.appending(path: "page-1.jpg"))?.extent.width == 1000)
        #expect(try String(contentsOf: entry.appending(path: "rows.txt"), encoding: .utf8) == model.rows.joined(separator: "\n"))
        #expect(try decoded(Receipt.self, "receipt.json", in: entry) == model.receipt)
        #expect(try decoded(ReceiptDetail.self, "matched.json", in: entry).id == model.detail?.id)

        let line = try #require(model.toLookAt.first)
        let product = try #require(try await model.api.products().parents.first?.products.first)
        let location = try #require(model.locations.first)
        #expect(await model.putIn(line, product: product, location: location.id, count: 7))
        let other = try #require(model.toLookAt.first)
        #expect(await model.setNotFood(true, other))
        let result = try decoded(ReceiptCollection.Result.self, "result.json", in: entry)
        #expect(result.counts[line.id.uuidString] == 7, "Still there after the next change")
        #expect(result.receipt.lines.first { $0.id == line.id }?.state == .putIn)
        #expect(result.receipt.lines.first { $0.id == other.id }?.state == .notFood)
    }

    @Test func aPhotoWithoutLinesIsKeptToo() async throws {
        let collection = collection()
        let model = model(collection)
        await model.read([CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 400, height: 600))])
        guard case .failed = model.phase else { Issue.record("read \(model.phase)"); return }
        let entry = try #require(collection.entries.first)
        #expect(FileManager.default.fileExists(atPath: entry.appending(path: "page-1.jpg").path))
        #expect(!FileManager.default.fileExists(atPath: entry.appending(path: "matched.json").path))
    }

    @Test func nothingIsKeptUnlessItIsTurnedOn() async throws {
        await model(collection(isOn: false)).read([try ReceiptParserTests.drawn()])
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func whereAPhotoWasTakenIsNotKept() async throws {
        let photo = try ReceiptParserTests.drawn().settingProperties([
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 46.2, kCGImagePropertyGPSLatitudeRef: "N"],
        ])
        let entry = try #require(try await collection().save([photo], rows: []))
        let file = try #require(CGImageSourceCreateWithURL(entry.appending(path: "page-1.jpg") as CFURL, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [CFString: Any]
        #expect(properties != nil)
        #expect(properties?[kCGImagePropertyGPSDictionary] == nil)
    }

    @Test func allOfThemAreOneFileAndCanBeDeleted() async throws {
        let collection = collection()
        for _ in 0..<2 { _ = try await collection.save([try ReceiptParserTests.drawn()], rows: ["REWE"]) }
        #expect(collection.entries.count == 2)
        let zip = try ReceiptCollection.Archive(directory: directory).zip()
        #expect(try Data(contentsOf: zip).starts(with: Data("PK".utf8)))
        try collection.removeAll()
        #expect(collection.entries.isEmpty)
    }
}

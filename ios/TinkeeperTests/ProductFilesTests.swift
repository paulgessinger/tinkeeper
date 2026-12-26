import Compression
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import Tinkeeper

/// The registry with the files of Germany. Everything else is not there.
actor FakeRegistry: HTTPTransport {
    struct File {
        let lines: [String]
        let from: Int?
        let to: Int
    }

    var files: [File]
    var error: URLError.Code?
    var isDamaged = false
    private(set) var asked: [String] = []

    init(_ files: File...) { self.files = files }

    func change(files: [File]? = nil, error: URLError.Code? = nil, isDamaged: Bool = false) {
        if let files { self.files = files }
        (self.error, self.isDamaged) = (error, isDamaged)
        asked = []
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        if let error { throw URLError(error) }
        let url = request.url!
        let name = url.lastPathComponent
        asked.append(name)
        func respond(_ body: Data, _ status: Int = 200) -> (Data, URLResponse) {
            (body, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        if name == "token" { return respond(Data(#"{"token": "abc"}"#.utf8)) }
        guard request.value(forHTTPHeaderField: "Authorization") == "Bearer abc" else { return respond(Data(), 401) }
        let packed = try files.map { ($0, try Self.pack($0.lines)) }
        if name == "de-v1" { return respond(Self.manifest(packed)) }
        guard let file = packed.first(where: { Self.digest($0.1) == name }) else { return respond(Data(), 404) }
        return respond(isDamaged ? file.1.dropLast() : file.1)
    }

    private static func manifest(_ files: [(File, Data)]) -> Data {
        let key = "io.github.paulgessinger.tinkeeper."
        let layers = files.map { file, data in
            let times = [("from", file.from), ("to", file.to)].compactMap { name, time in
                time.map { #""\#(key)\#(name)": "\#($0)""# }
            }
            return """
                {"mediaType": "application/vnd.tinkeeper.products.v1.jsonl+xz", "digest": "\(digest(data))",
                "size": \(data.count), "annotations": {\(times.joined(separator: ","))}}
                """
        }
        let other = #"{"mediaType": "application/vnd.tinkeeper.nutrition.v1.jsonl+xz", "digest": "sha256:0", "size": 1}"#
        return Data("""
            {"layers": [\((layers + [other]).joined(separator: ","))], "annotations": {"\(key)covered": "1798106400"}}
            """.utf8)
    }

    private static func digest(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func pack(_ lines: [String]) throws -> Data {
        var packed = Data()
        let filter = try OutputFilter(.compress, using: .lzma) { if let data = $0 { packed.append(data) } }
        try filter.write(Data(lines.map { $0 + "\n" }.joined().utf8))
        try filter.finalize()
        return packed
    }
}

struct ProductFilesTests {
    private nonisolated final class Clock: Sendable {
        private let time = Mutex(Date(timeIntervalSince1970: 1_798_106_400))

        var now: Date { time.withLock { $0 } }
        func pass(days: Double) { time.withLock { $0 += days * 24 * 60 * 60 } }
    }

    private static let cola = "5449000000996"
    private static let eggs = "4000000002741"
    private static let base = FakeRegistry.File(lines: [
        #"{"code":"4000000002741","lang":"de","product_name":"Eier","quantity":"10 Stück"}"#,
        #"{"code":"5449000000996","lang":"en","product_name":"Cola","brands":"Coca-Cola","quantity":"330 ml","#
            + #""product_quantity":330,"product_quantity_unit":"ml","categories_tags":["en:beverages","en:colas"],"#
            + #""packagings":[{"shape":"en:jar"}],"front":"de.7","product_name_fr":"Coca","new_field":[1]}"#,
        #"{"code":"96385074","lang":"de","categories_tags":["en:beverages","en:colas"]}"#,
    ], from: nil, to: 10)

    private let clock = Clock()
    private let folder = URL.temporaryDirectory.appending(path: "ProductFilesTests-\(UUID())")

    private func open(_ registry: FakeRegistry, region: Locale.Region? = .germany) -> ProductFiles {
        ProductFiles(folder: folder, region: region, transport: registry, now: { [clock] in clock.now })
    }

    private func name(_ code: String, in files: ProductFiles) async throws -> String? {
        guard let product = await files.product(code) else { return nil }
        let content = try JSONSerialization.jsonObject(with: Data(product.utf8)) as? [String: Any]
        return content?["product_name"] as? String
    }

    @Test func findsProductsWithoutAConnection() async throws {
        let registry = FakeRegistry(Self.base)
        let files = open(registry)
        #expect(await files.state(.germany) == .waiting)
        #expect(await files.product(Self.cola) == nil)
        await files.update()
        #expect(await files.state(.germany) == .loaded(count: 3, until: Date(timeIntervalSince1970: 1_798_106_400)))
        #expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)

        // The same after another start of the app
        let offline = open(FakeRegistry())
        let cola = try #require(await offline.product(Self.cola))
        #expect(cola == """
            {"brands":"Coca-Cola","categories_tags":["en:beverages","en:colas"],"code":"5449000000996",\
            "image_front_small_url":"https:\\/\\/images.openfoodfacts.org\\/images\\/products\\/544\\/900\\/000\\/0996\\/front_de.7.200.jpg",\
            "lang":"en","packagings":[{"shape":"en:jar"}],"product_name":"Cola","product_name_fr":"Coca",\
            "product_quantity":330,"product_quantity_unit":"ml","quantity":"330 ml"}
            """)
        #expect(await offline.product("96385074") != nil)
        #expect(await offline.product("0000096385074") == nil)
        #expect(await offline.product("3017620422003") == nil)
    }

    @Test func addsChangesAfterAWeek() async throws {
        let registry = FakeRegistry(Self.base)
        let files = open(registry)
        await files.update()
        let step = FakeRegistry.File(lines: [
            #"{"code":"3017620422003","product_name":"Nutella"}"#, #"{"code":"4000000002741","deleted":true}"#,
            #"{"code":"5449000000996","product_name":"Cola neu"}"#,
        ], from: 10, to: 20)
        let newBase = FakeRegistry.File(lines: [#"{"code":"96385074"}"#], from: nil, to: 20)
        await registry.change(files: [newBase, step])
        clock.pass(days: 5)
        await files.update()
        #expect(await registry.asked.isEmpty)
        clock.pass(days: 3)
        await files.update()
        // Not the new base, as the changes are enough.
        #expect(await registry.asked.count == 3)
        #expect(try await name("3017620422003", in: files) == "Nutella")
        #expect(try await name(Self.cola, in: files) == "Cola neu")
        #expect(await files.product(Self.eggs) == nil)
        guard case .loaded(count: 3, _) = await files.state(.germany) else { return #expect(Bool(false)) }

        // After a long time there are only changes that it cannot use.
        let later = FakeRegistry.File(lines: [#"{"code":"96385074","product_name":"Bier"}"#], from: 30, to: 40)
        await registry.change(files: [FakeRegistry.File(lines: Self.base.lines, from: nil, to: 30), later])
        clock.pass(days: 100)
        await files.update()
        #expect(try await name(Self.cola, in: files) == "Cola")
        #expect(try await name("96385074", in: files) == "Bier")
        #expect(await files.product("3017620422003") == nil)
    }

    @Test func waitsForWiFi() async {
        let registry = FakeRegistry(Self.base)
        await registry.change(error: .notConnectedToInternet)
        let files = open(registry)
        await files.update()
        #expect(await files.state(.germany) == .waiting)
        await registry.change()
        await files.update()
        #expect(await files.product(Self.cola) != nil)
    }

    @Test func doesNotUseADamagedFile() async {
        let registry = FakeRegistry(Self.base)
        await registry.change(isDamaged: true)
        let files = open(registry)
        await files.update()
        #expect(await files.state(.germany) == .failed)
        await registry.change()
        // Not again and again
        await files.update()
        #expect(await registry.asked.isEmpty)
        clock.pass(days: 0.3)
        await files.update()
        #expect(await files.product(Self.cola) != nil)
    }

    @Test func countriesCanBeChosen() async throws {
        let registry = FakeRegistry(Self.base)
        let files = open(registry, region: Locale.Region("US"))
        await files.update()
        #expect(await registry.asked.isEmpty)
        await files.turn(.germany, on: true)
        // Its files are not there, which does not matter for the others.
        await files.turn(.france, on: true)
        await files.update()
        #expect(await files.state(.france) == .failed)
        #expect(await files.product(Self.cola) != nil)

        await files.turn(.germany, on: false)
        #expect(await files.product(Self.cola) == nil)
        let next = open(registry)
        #expect(await next.state(.germany) == .off)
        #expect(await next.state(.france) == .waiting)
        await next.removeAll()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    /// The same cases as in `server/importer/src/files.rs`
    @Test func knowsWhichFilesItNeeds() throws {
        func needed(_ version: Int?, base: Int, _ steps: (Int, Int)...) throws -> [Int] {
            func layer(_ from: Int?, _ to: Int) -> String {
                let key = "io.github.paulgessinger.tinkeeper."
                let start = from.map { #""\#(key)from": "\#($0)","# } ?? ""
                return """
                    {"mediaType": "application/vnd.tinkeeper.products.v1.jsonl+xz", "digest": "", "size": 1,
                    "annotations": {\(start) "\(key)to": "\(to)"}}
                    """
            }
            let layers = ([layer(nil, base)] + steps.map(layer)).joined(separator: ",")
            let list = try JSONDecoder().decode(PublishedProducts.self, from: Data("""
                {"layers": [\(layers)], "annotations": {"io.github.paulgessinger.tinkeeper.covered": "9"}}
                """.utf8))
            return list.needed(version).map { $0.from == nil ? 0 : $0.to }
        }
        func some(_ version: Int?) throws -> [Int] { try needed(version, base: 20, (0, 10), (10, 25), (25, 30)) }
        #expect(try some(30) == [])
        #expect(try some(25) == [30])
        #expect(try some(12) == [25, 30])
        #expect(try some(0) == [10, 25, 30])
        for version in [nil, -1, 31] { #expect(try some(version) == [0, 25, 30]) }
        #expect(try needed(20, base: 20) == [])
        #expect(try needed(10, base: 20) == [0])
        #expect(throws: (any Error).self) { try needed(nil, base: 20, (0, 10), (15, 25)) }
        #expect(throws: (any Error).self) { try needed(nil, base: 20, (21, 25)) }
    }

    /// Through the page for scanning
    @Test func lookupsUseThem() async throws {
        let files = open(FakeRegistry(Self.base))
        let source = FakeOpenFoodFacts(.notFound, .notFound)
        let api = LocalAPI(
            folder.appending(path: "household/household.sqlite"), firstLocations: ["Pantry"],
            source: OpenFoodFacts(transport: source, pictures: folder.appending(path: "pictures")), products: files)
        #expect(try await api.lookUp(Self.cola).status == .notFound)
        await files.update()
        // Also what was not found before
        let cola = try await api.lookUp(Self.cola)
        #expect((cola.status, cola.info?.name, cola.info?.brand) == (.found, "Cola", "Coca-Cola"))
        #expect(cola.info?.shape == .jar)
        #expect(cola.info?.picture != nil)
        #expect(try await api.lookUp(Self.eggs).info?.size?.unit == .pieces)
        #expect(await source.asked.count == 1)
        #expect(try await api.lookUp("3017620422003").status == .notFound)
        #expect(await source.asked.count == 2)
    }
}

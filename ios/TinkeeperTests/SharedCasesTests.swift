import Foundation
import Testing
@testable import Tinkeeper

private nonisolated extension KeyedDecodingContainer {
    /// Requires the key to be present, even when its value is JSON `null`.
    func decodeNullable<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? {
        guard contains(key) else {
            throw DecodingError.keyNotFound(
                key,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Missing required nullable key '\(key.stringValue)'"))
        }
        return try decodeIfPresent(type, forKey: key)
    }
}

/// Shared test cases in `api/cases/`, run by Rust (`rules`), Python (`server`), and Swift (`ios`);
/// Android is not wired up yet while on hold.
@Suite struct SharedCasesTests {
    private final class Here {}

    private func load<T: Decodable>(_ name: String, as type: T.Type = T.self) throws -> T {
        let url = try #require(
            Bundle(for: Here.self).url(forResource: name, withExtension: "json", subdirectory: "cases"))
        return try JSONDecoder.tinkeeper.decode(T.self, from: Data(contentsOf: url))
    }

    private nonisolated struct BarcodesCases: Decodable {
        struct TextCase: Decodable {
            let input: String
            let expected: String?

            private enum CodingKeys: String, CodingKey { case input, expected }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                input = try container.decode(String.self, forKey: .input)
                expected = try container.decodeNullable(String.self, forKey: .expected)
            }
        }

        struct ShopInternalCase: Decodable {
            let code: String
            let expected: Bool
        }

        let normalise: [TextCase]
        let typed: [TextCase]
        let shopInternal: [ShopInternalCase]
    }

    @Test func barcodes() throws {
        let cases = try load("barcodes", as: BarcodesCases.self)
        #expect(!cases.normalise.isEmpty)
        #expect(!cases.typed.isEmpty)
        #expect(!cases.shopInternal.isEmpty)
        for item in cases.normalise {
            let got = ScannedCode.isValid(item.input) ? ScannedCode.normalised(item.input) : nil
            #expect(got == item.expected, "\(item.input)")
        }
        for item in cases.typed {
            let got = ScannedCode.typed(item.input).map(ScannedCode.normalised)
            #expect(got == item.expected, "\(item.input)")
        }
        for item in cases.shopInternal {
            #expect(ScannedCode.isShopInternal(item.code) == item.expected, "\(item.code)")
        }
    }

    private nonisolated struct DatesCases: Decodable {
        struct LinesCase: Decodable {
            let lines: [String]
            let expected: LocalDate?

            private enum CodingKeys: String, CodingKey { case lines, expected }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                lines = try container.decode([String].self, forKey: .lines)
                expected = try container.decodeNullable(LocalDate.self, forKey: .expected)
            }
        }

        struct TextCase: Decodable {
            let input: String
            let expected: LocalDate?

            private enum CodingKeys: String, CodingKey { case input, expected }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                input = try container.decode(String.self, forKey: .input)
                expected = try container.decodeNullable(LocalDate.self, forKey: .expected)
            }
        }

        let today: LocalDate
        let find: [LinesCase]
        let passed: [LinesCase]
        let typed: [TextCase]
    }

    @Test func dates() throws {
        let cases = try load("dates", as: DatesCases.self)
        #expect(!cases.find.isEmpty)
        #expect(!cases.passed.isEmpty)
        #expect(!cases.typed.isEmpty)
        for item in cases.find {
            #expect(PrintedDate.find(in: item.lines, today: cases.today) == item.expected, "\(item.lines)")
        }
        for item in cases.passed {
            #expect(PrintedDate.findPassed(in: item.lines, today: cases.today) == item.expected, "\(item.lines)")
        }
        for item in cases.typed {
            #expect(PrintedDate.typed(item.input, today: cases.today) == item.expected, "\(item.input)")
        }
    }

    private nonisolated struct DrawingsCases: Decodable {
        struct PickCase: Decodable {
            let productId: UUID
            let shape: PackageShape
            let look: PackageLook?
            let drawing: String
            let palette: String

            private enum CodingKeys: String, CodingKey { case productId, shape, look, drawing, palette }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                productId = try container.decode(UUID.self, forKey: .productId)
                shape = try container.decode(PackageShape.self, forKey: .shape)
                look = try container.decodeNullable(PackageLook.self, forKey: .look)
                drawing = try container.decode(String.self, forKey: .drawing)
                palette = try container.decode(String.self, forKey: .palette)
            }
        }

        struct FitsCase: Decodable {
            let shape: PackageShape?
            let look: PackageLook
            let expected: Bool

            private enum CodingKeys: String, CodingKey { case shape, look, expected }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                shape = try container.decodeNullable(PackageShape.self, forKey: .shape)
                look = try container.decode(PackageLook.self, forKey: .look)
                expected = try container.decode(Bool.self, forKey: .expected)
            }
        }

        let pick: [PickCase]
        let fits: [FitsCase]
    }

    @Test func drawings() throws {
        let cases = try load("drawings", as: DrawingsCases.self)
        #expect(!cases.pick.isEmpty)
        #expect(!cases.fits.isEmpty)
        for item in cases.pick {
            let art = PackageArt(shape: item.shape, look: item.look, productId: item.productId)
            #expect(
                art == PackageArt(item.drawing, item.palette),
                "\(item.productId) \(item.shape) \(String(describing: item.look))")
        }
        let productId = try #require(UUID(uuidString: "c0a8f1d2-77e4-4b1a-9c3d-5e6f708192a3"))
        for item in cases.fits {
            let label = "\(String(describing: item.shape)) \(item.look)"
            #expect(item.look.fits(item.shape) == item.expected, "\(label)")
            let shape = item.shape ?? .other
            let art = PackageArt(shape: shape, look: item.look, productId: productId)
            if item.expected {
                #expect(art == PackageArt(item.look.drawing, item.look.palette), "\(label)")
            } else {
                #expect(art == PackageArt(shape: shape, look: nil, productId: productId), "\(label)")
            }
        }
    }

    private nonisolated struct ServerAddressesCases: Decodable {
        struct ParseCase: Decodable {
            let input: String
            let url: String?
            let error: String?

            private enum CodingKeys: String, CodingKey { case input, url, error }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                input = try container.decode(String.self, forKey: .input)
                url = try container.decodeNullable(String.self, forKey: .url)
                error = try container.decodeNullable(String.self, forKey: .error)
            }
        }

        struct DisplayCase: Decodable {
            let input: String
            let expected: String
        }

        struct LinkCase: Decodable {
            let input: String
            let expected: String?

            private enum CodingKeys: String, CodingKey { case input, expected }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                input = try container.decode(String.self, forKey: .input)
                expected = try container.decodeNullable(String.self, forKey: .expected)
            }
        }

        let parse: [ParseCase]
        let display: [DisplayCase]
        let link: [LinkCase]
    }

    @Test func serverAddresses() throws {
        let cases = try load("server-addresses", as: ServerAddressesCases.self)
        #expect(!cases.parse.isEmpty)
        #expect(!cases.display.isEmpty)
        #expect(!cases.link.isEmpty)
        for item in cases.parse {
            if let expected = item.url {
                #expect(try ServerAddress.parse(item.input).absoluteString == expected, "\(item.input)")
            } else {
                let expectedError: ServerAddress.Problem
                switch item.error {
                case "insecure": expectedError = .insecure
                case "invalid": expectedError = .invalid
                default:
                    Issue.record("Unexpected error kind: \(String(describing: item.error))")
                    continue
                }
                #expect(throws: expectedError, "\(item.input)") {
                    _ = try ServerAddress.parse(item.input)
                }
            }
        }
        for item in cases.display {
            #expect(ServerAddress.display(try ServerAddress.parse(item.input)) == item.expected, "\(item.input)")
        }
        for item in cases.link {
            let url = try #require(URL(string: item.input))
            #expect(ServerAddress.inLink(url)?.absoluteString == item.expected, "\(item.input)")
        }
    }

    private nonisolated struct SizesCases: Decodable {
        struct SizeCase: Decodable {
            let value: Double
            let unit: Size.Unit
            let expected: String
        }

        struct MinimumCase: Decodable {
            let value: Double
            let unit: Minimum.Unit
            let expected: String
        }

        let format: [SizeCase]
        let minimum: [MinimumCase]
    }

    @Test func sizes() throws {
        let cases = try load("sizes", as: SizesCases.self)
        #expect(!cases.format.isEmpty)
        #expect(!cases.minimum.isEmpty)
        for item in cases.format {
            #expect(
                StockText.size(Size(value: item.value, unit: item.unit)) == item.expected,
                "\(item.value) \(item.unit.rawValue)")
        }
        for item in cases.minimum {
            #expect(
                StockText.minimum(Minimum(value: item.value, unit: item.unit)) == item.expected,
                "\(item.value) \(item.unit.rawValue)")
        }
    }

    private nonisolated struct ChangesCases: Decodable {
        struct EventInput: Decodable {
            let type: StockEvent.Kind
            let productName: String
            let delta: Int
            let moved: StockEvent.Moved?
            let dated: StockEvent.Dated?
            let weighed: StockEvent.Weighed?
            let measured: StockEvent.Measured?
            let weight: Int?
            let amount: Part?
            let left: Part?
        }

        struct SentenceCase: Decodable {
            let event: EventInput
            let expected: String
        }

        let sentences: [SentenceCase]
    }

    @Test func changes() throws {
        let cases = try load("changes", as: ChangesCases.self)
        #expect(!cases.sentences.isEmpty)
        let zero = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000000"))
        for item in cases.sentences {
            let event = StockEvent(
                id: zero, type: item.event.type, productId: zero, productName: item.event.productName,
                parent: ParentRef(id: zero, name: item.event.productName), delta: item.event.delta,
                moved: item.event.moved, dated: item.event.dated, weighed: item.event.weighed,
                measured: item.event.measured, weight: item.event.weight, amount: item.event.amount,
                left: item.event.left, userName: "Demo", createdAt: .now, undoes: nil, undoneBy: nil)
            #expect(
                StockText.sentence(for: event) == item.expected,
                "\(item.event.type.rawValue) \(item.event.delta) -> \(item.expected)")
        }
    }
}

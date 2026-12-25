import Foundation
import Synchronization
import Testing
@testable import Tinkeeper

/// Gives these answers in turn. After them, there is no connection.
actor FakeOpenFoodFacts: HTTPTransport {
    enum Answer {
        case product(String), notFound, body(Data), status(Int, retryAfter: String? = nil), failed(URLError.Code)
    }

    private var answers: [Answer]
    private(set) var asked: [URLRequest] = []

    init(_ answers: Answer...) { self.answers = answers }

    init(repeating answer: Answer, count: Int) { answers = Array(repeating: answer, count: count) }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        asked.append(request)
        func respond(_ status: Int, _ body: Data, retryAfter: String? = nil) -> (Data, URLResponse) {
            let headers = retryAfter.map { ["Retry-After": $0] }
            return (
                body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
        }
        switch answers.isEmpty ? .failed(.notConnectedToInternet) : answers.removeFirst() {
        case let .product(product): return respond(200, Data(#"{"status": 1, "product": \#(product)}"#.utf8))
        case .notFound: return respond(404, Data(#"{"status": 0}"#.utf8))
        case let .body(body): return respond(200, body)
        case let .status(status, retryAfter): return respond(status, Data("<html>".utf8), retryAfter: retryAfter)
        case let .failed(code): throw URLError(code)
        }
    }
}

struct OpenFoodFactsTests {
    private nonisolated final class Clock: Sendable {
        private let time = Mutex(Date(timeIntervalSince1970: 1_798_106_400))

        var now: Date { time.withLock { $0 } }
        func pass(_ seconds: TimeInterval) { time.withLock { $0 += seconds } }
    }

    private let clock = Clock()
    private let folder = URL.temporaryDirectory.appending(path: "OpenFoodFactsTests-\(UUID())")

    private func source(_ server: FakeOpenFoodFacts) -> OpenFoodFacts {
        OpenFoodFacts(transport: server, pictures: folder, now: { [clock] in clock.now })
    }

    private func isUnavailable(_ source: OpenFoodFacts) async throws -> Bool {
        do {
            _ = try await source.product("5449000000996")
            return false
        } catch is OpenFoodFacts.Unavailable {
            return true
        }
    }

    @Test func asksForOneProduct() async throws {
        let server = FakeOpenFoodFacts(.product(#"{"product_name": "Cola"}"#), .notFound)
        let source = source(server)
        #expect(try await source.product("5449000000996") == #"{"product_name":"Cola"}"#)
        #expect(try await source.product("4000000002741") == nil)
        let request = try #require(await server.asked.first)
        let url = try #require(request.url?.absoluteString)
        #expect(url.hasPrefix("https://world.openfoodfacts.org/api/v2/product/5449000000996?fields=code,"))
        let sender = try #require(request.value(forHTTPHeaderField: "User-Agent"))
        #expect(sender.hasPrefix("Tinkeeper-iOS/"))
        #expect(sender.hasSuffix(" (https://github.com/paulgessinger/tinkeeper)"))
    }

    @Test func staysBelowTheirLimit() async throws {
        let server = FakeOpenFoodFacts(repeating: .notFound, count: 20)
        let source = source(server)
        for _ in 0..<15 { #expect(try await !isUnavailable(source)) }
        clock.pass(62)
        #expect(try await isUnavailable(source))
        #expect(await server.asked.count == 15)
        clock.pass(1)
        #expect(try await !isUnavailable(source))
    }

    @Test(arguments: [
        FakeOpenFoodFacts.Answer.status(500), .status(404), .status(200), .failed(.timedOut),
        .body(Data(#"{"status": 1}"#.utf8)),
    ])
    func waitsLongerAfterEachFailure(_ failure: FakeOpenFoodFacts.Answer) async throws {
        let server = FakeOpenFoodFacts(failure, failure, .notFound, failure, .notFound)
        let source = source(server)
        // After an answer, it starts again with the short one.
        for (delay, fails) in [(10.0, true), (20, true), (0, false), (10, true), (0, false)] {
            #expect(try await isUnavailable(source) == fails)
            guard delay > 0 else { continue }
            let asked = await server.asked.count
            clock.pass(delay - 1)
            #expect(try await isUnavailable(source))
            #expect(await server.asked.count == asked)
            clock.pass(1)
        }
    }

    @Test func waitsAsLongAsTheySay() async throws {
        let server = FakeOpenFoodFacts(
            .status(429, retryAfter: "300"), .status(429, retryAfter: "1000000"), .notFound)
        let source = source(server)
        for delay in [300.0, 3600] {
            #expect(try await isUnavailable(source))
            clock.pass(delay - 1)
            #expect(try await isUnavailable(source))
            clock.pass(1)
        }
        #expect(try await !isUnavailable(source))
        #expect(await server.asked.count == 3)
    }

    @Test(arguments: [URLError.Code.notConnectedToInternet, .cancelled])
    func asksAgainAtOnceWithAConnection(_ code: URLError.Code) async throws {
        let source = source(FakeOpenFoodFacts(.failed(code), .notFound))
        #expect(try await isUnavailable(source))
        #expect(try await !isUnavailable(source))
    }

    private let record = #"{"image_front_url": "https://images.openfoodfacts.org/cola.jpg"}"#
    private let picture = Data([0xFF, 0xD8, 0xFF, 1])

    @Test func loadsAPictureOnce() async throws {
        let server = FakeOpenFoodFacts(.status(500), .body(picture))
        let source = source(server)
        #expect(await source.picture("1", of: record) == nil)
        #expect(await source.picture("1", of: record) == nil)
        #expect(await server.asked.count == 1)
        clock.pass(60)
        #expect(await source.picture("1", of: record) == picture)
        #expect(await source.picture("1", of: record) == picture)
        #expect(await server.asked.map(\.url?.host) == ["images.openfoodfacts.org", "images.openfoodfacts.org"])
    }

    @Test func onlyTakesPictures() async throws {
        let large = picture + Data(count: 2 * 1024 * 1024)
        let source = source(FakeOpenFoodFacts(.body(Data("<html>".utf8)), .body(large)))
        #expect(await source.picture("1", of: record) == nil)
        #expect(await source.picture("2", of: record) == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path))

        let server = FakeOpenFoodFacts(.body(picture))
        let elsewhere = #"{"image_front_url": "https://example.org/cola.jpg"}"#
        #expect(await self.source(server).picture("1", of: elsewhere) == nil)
        #expect(await server.asked.isEmpty)
    }
}

import Foundation
import TinkeeperRules

/// Asks Open Food Facts from this iPhone, for using the app without a server. With one, the server does it.
///
/// They see the address of the phone and the barcode, but nothing else is sent.
actor OpenFoodFacts {
    /// There is no answer now. This says nothing about the product.
    struct Unavailable: Error {}

    private struct Answer {
        let status: Int
        let retryAfter: TimeInterval?
        let body: Data
    }

    /// They allow 15 products a minute. The extra seconds are for requests that arrive late.
    private static let requests = 15
    private static let period: TimeInterval = 63
    private static let firstDelay: TimeInterval = 10
    private static let longestDelay: TimeInterval = 60 * 60
    private static let project = "https://github.com/paulgessinger/tinkeeper"
    private static let pictureLimit = 2 * 1024 * 1024
    private static let pictureRetry: TimeInterval = 60
    /// These come from the phone, not from Open Food Facts.
    private static let noConnection: [URLError.Code] = [
        .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .cancelled,
    ]

    private let transport: any HTTPTransport
    /// The system can empty it at any time. Then they are loaded again.
    private let pictures: URL
    private let now: @Sendable () -> Date
    private var sent: [Date] = []
    private var failures = 0
    private var blockedUntil = Date.distantPast
    private var missingPictures: [String: Date] = [:]

    init(
        transport: any HTTPTransport = OpenFoodFacts.session,
        pictures: URL = .cachesDirectory.appending(path: "pictures", directoryHint: .isDirectory),
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.transport = transport
        self.pictures = pictures
        self.now = now
    }

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 20
        // They ask for pictures one at a time.
        configuration.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: configuration)
    }()

    /// The record as they have it, or nil if they do not know the barcode.
    func product(_ code: String) async throws -> String? {
        let start = now()
        guard start >= blockedUntil else { throw Unavailable() }
        sent.removeAll { start.timeIntervalSince($0) >= Self.period }
        guard sent.count < Self.requests else { throw Unavailable() }
        sent.append(start)

        let url = URL(string: "https://world.openfoodfacts.org/api/v2/product/\(code)")!
            .appending(queryItems: [URLQueryItem(name: "fields", value: openFoodFactsFields().joined(separator: ","))])
        let answer: Answer
        do {
            answer = try await load(url)
        } catch {
            let isLocal = (error as? URLError).map { Self.noConnection.contains($0.code) } ?? false
            if !isLocal, !(error is CancellationError) { failed() }
            throw Unavailable()
        }
        let content = try? JSONSerialization.jsonObject(with: answer.body) as? [String: Any]
        if answer.status == 200, let product = content?["product"] as? [String: Any],
           let text = try? JSONSerialization.data(withJSONObject: product) {
            failures = 0
            return String(decoding: text, as: UTF8.self)
        }
        // A 404 without this comes from something else than the product database.
        if [200, 404].contains(answer.status), content?["status"] as? Int == 0 {
            failures = 0
            return nil
        }
        failed(retryAfter: answer.retryAfter)
        throw Unavailable()
    }

    /// The front of the package from that record. Kept, so that it is loaded once.
    func picture(_ code: String, of product: String) async -> Data? {
        if let stored = storedPicture(code) { return stored }
        if let until = missingPictures[code], now() < until { return nil }
        guard let url = openFoodFactsPicture(product: product).flatMap(URL.init(string:)),
              let answer = try? await load(url), answer.status == 200, answer.body.count <= Self.pictureLimit,
              Self.isPicture(answer.body) else {
            missingPictures[code] = now() + Self.pictureRetry
            return nil
        }
        try? FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        try? answer.body.write(to: pictures.appending(path: code), options: .atomic)
        return answer.body
    }

    /// Asks nobody.
    func storedPicture(_ code: String) -> Data? { try? Data(contentsOf: pictures.appending(path: code)) }

    func removePictures() { try? FileManager.default.removeItem(at: pictures) }

    private func load(_ url: URL) async throws -> Answer {
        var request = URLRequest(url: url)
        // They want to know which apps ask, and how to reach somebody.
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        request.setValue("Tinkeeper-iOS/\(version) (\(Self.project))", forHTTPHeaderField: "User-Agent")
        let (body, response) = try await transport.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return Answer(
            status: response.statusCode,
            retryAfter: response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init), body: body)
    }

    private func failed(retryAfter: TimeInterval? = nil) {
        failures += 1
        let delay = Self.firstDelay * pow(2, Double(min(failures - 1, 20)))
        blockedUntil = now() + min(max(delay, retryAfter ?? 0), Self.longestDelay)
    }

    private static func isPicture(_ data: Data) -> Bool {
        data.starts(with: [0xFF, 0xD8, 0xFF]) || data.starts(with: [0x89, 0x50, 0x4E, 0x47])
            || (data.starts(with: "RIFF".utf8) && data.dropFirst(8).starts(with: "WEBP".utf8))
    }
}

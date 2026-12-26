import CryptoKit
import Foundation

/// Keeps products of some countries on this iPhone, for using the app without a server. They are found without a
/// connection, and Open Food Facts only has to be asked about the others.
///
/// The files are made from Open Food Facts every night, see `api/products.md`. They come from ghcr.io, which sees the
/// address of the phone, but not what is scanned.
actor ProductFiles {
    nonisolated enum Country: String, CaseIterable, Codable, Identifiable {
        case germany = "de", austria = "at", switzerland = "ch", france = "fr"

        var id: Self { self }
        var name: String { Locale.current.localizedString(forRegionCode: rawValue) ?? rawValue }
        fileprivate var file: String { "\(rawValue).sqlite" }
    }

    nonisolated enum State: Equatable {
        case off, waiting, loading, failed
        case loaded(count: Int, until: Date)
    }

    private struct Settings: Codable {
        var countries: Set<Country>
        /// Of those that are there
        var nextUpdate: [Country: Date] = [:]
    }

    private struct Unexpected: Error { let status: Int }

    private static let address = "https://ghcr.io"
    private static let repository = "paulgessinger/tinkeeper/products"
    private static let day: TimeInterval = 24 * 60 * 60
    private static let retry: TimeInterval = 6 * 60 * 60
    /// The network is not one that may be used for this.
    private static let noConnection: [URLError.Code] = [
        .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .networkConnectionLost, .cancelled,
    ]

    private let folder: URL
    private let transport: any HTTPTransport
    private let now: @Sendable () -> Date
    private var settings: Settings
    private var files: [Country: ProductFile] = [:]
    private var loading: Country?
    private var failed: Set<Country> = []
    private var running: Task<Void, Never>?

    /// Starts with the country of this iPhone, if there are files for it.
    init(
        folder: URL = .applicationSupportDirectory.appending(path: "products", directoryHint: .isDirectory),
        region: Locale.Region? = Locale.current.region, transport: any HTTPTransport = ProductFiles.session,
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.folder = folder
        self.transport = transport
        self.now = now
        let stored = try? Data(contentsOf: folder.appending(path: "settings.json"))
        let own = region.flatMap { Country(rawValue: $0.identifier.lowercased()) }
        settings = stored.flatMap { try? JSONDecoder().decode(Settings.self, from: $0) }
            ?? Settings(countries: own.map { [$0] } ?? [])
    }

    /// Only over Wi-Fi. Elsewhere it waits until the app is opened again.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.allowsExpensiveNetworkAccess = false
        configuration.allowsConstrainedNetworkAccess = false
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 15 * 60
        return URLSession(configuration: configuration)
    }()

    /// The record in the form of the API of Open Food Facts, or nil if no file has it.
    func product(_ code: String) -> String? {
        for country in Country.allCases where settings.countries.contains(country) {
            if let product = try? file(country)?.product(code) { return product }
        }
        return nil
    }

    func state(_ country: Country) -> State {
        guard settings.countries.contains(country) else { return .off }
        if loading == country { return .loading }
        if let content = try? file(country)?.content() {
            return .loaded(count: content.count, until: content.coveredUntil)
        }
        return failed.contains(country) ? .failed : .waiting
    }

    func turn(_ country: Country, on isOn: Bool) {
        if isOn {
            settings.countries.insert(country)
        } else {
            settings.countries.remove(country)
            settings.nextUpdate[country] = nil
            remove(country)
        }
        failed.remove(country)
        save()
    }

    /// Everything, also what was chosen.
    func removeAll() {
        running?.cancel()
        for country in Country.allCases { remove(country) }
        settings.countries = []
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Loading

    /// Loads what is missing, and looks for changes about once a week.
    func update() async {
        // After one that is already running, there can be another country.
        while let running { await running.value }
        let task = Task { await updateAll() }
        running = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func updateAll() async {
        defer { running = nil }
        for country in Country.allCases where settings.countries.contains(country) {
            guard !Task.isCancelled else { return }
            if let next = settings.nextUpdate[country], now() < next { continue }
            loading = country
            defer { loading = nil }
            do {
                try await update(country)
                failed.remove(country)
                // Not all phones on the same day.
                plan(country, in: .random(in: 6...8) * Self.day)
            } catch let error as URLError where Self.noConnection.contains(error.code) {
                // As soon as there is Wi-Fi
            } catch is CancellationError {
                return
            } catch {
                failed.insert(country)
                plan(country, in: Self.retry)
            }
        }
    }

    private func update(_ country: Country) async throws {
        let token = try await token()
        let tag = "\(country.rawValue)-v1"
        let list = try JSONDecoder().decode(
            PublishedProducts.self,
            from: await get(
                "\(Self.address)/v2/\(Self.repository)/manifests/\(tag)", token: token,
                accept: "application/vnd.oci.image.manifest.v1+json"))
        for file in list.needed(try file(country)?.content()?.version) {
            let data = try await get("\(Self.address)/v2/\(Self.repository)/blobs/\(file.digest)", token: token)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard file.digest == "sha256:\(digest)" else { throw PublishedProducts.Damaged() }
            // It can have been turned off since.
            guard settings.countries.contains(country) else { return }
            if file.from == nil {
                try await replace(country, with: data, version: file.to, coveredUntil: list.coveredUntil)
            } else if let old = try self.file(country) {
                try await Self.add(data, to: old, version: file.to, coveredUntil: list.coveredUntil)
            }
        }
    }

    /// The old one is in use until the new one is complete.
    private func replace(_ country: Country, with data: Data, version: Int, coveredUntil: Date) async throws {
        let new = folder.appending(path: "new", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: new)
        defer { try? FileManager.default.removeItem(at: new) }
        let file = try ProductFile(new.appending(path: country.file))
        try keepOutOfBackups()
        try await Self.add(data, to: file, version: version, coveredUntil: coveredUntil)
        try file.close()
        guard settings.countries.contains(country) else { return }
        remove(country)
        try FileManager.default.moveItem(at: new.appending(path: country.file), to: folder.appending(path: country.file))
    }

    /// Takes some seconds for all products, and lookups must not wait for it.
    @concurrent private static func add(
        _ data: Data, to file: ProductFile, version: Int, coveredUntil: Date
    ) async throws {
        try file.add(data, version: version, coveredUntil: coveredUntil)
    }

    /// Everybody gets one, but the registry wants it.
    private func token() async throws -> String {
        struct Answer: Decodable { let token: String }
        let url = "\(Self.address)/token?service=ghcr.io&scope=repository:\(Self.repository):pull"
        return try JSONDecoder().decode(Answer.self, from: await get(url)).token
    }

    private func get(_ url: String, token: String? = nil, accept: String? = nil) async throws -> Data {
        var request = URLRequest(url: URL(string: url)!)
        request.setValue("Tinkeeper-iOS/\(Bundle.main.version)", forHTTPHeaderField: "User-Agent")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let accept { request.setValue(accept, forHTTPHeaderField: "Accept") }
        let (data, response) = try await transport.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Unexpected(status: status) }
        return data
    }

    // MARK: Files

    private func file(_ country: Country) throws -> ProductFile? {
        if let file = files[country] { return file }
        let url = folder.appending(path: country.file)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            files[country] = try ProductFile(url)
        } catch {
            // It is of no use, and can be loaded again.
            remove(country)
            settings.nextUpdate[country] = nil
        }
        return files[country]
    }

    private func remove(_ country: Country) {
        try? files.removeValue(forKey: country)?.close()
        for end in ["", "-wal", "-shm", "-journal"] {
            try? FileManager.default.removeItem(at: folder.appending(path: country.file + end))
        }
    }

    private func plan(_ country: Country, in time: TimeInterval) {
        guard settings.countries.contains(country) else { return }
        settings.nextUpdate[country] = now() + time
        save()
    }

    private func save() {
        // If this does not work, the next start asks again.
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? keepOutOfBackups()
        try? JSONEncoder().encode(settings).write(to: folder.appending(path: "settings.json"), options: .atomic)
    }

    private func keepOutOfBackups() throws {
        var folder = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
    }
}

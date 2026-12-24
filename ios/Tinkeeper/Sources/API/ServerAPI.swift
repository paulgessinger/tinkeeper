import Foundation

nonisolated protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

nonisolated extension URLSession: HTTPTransport {}

nonisolated struct ServerAPI: TinkeeperAPI {
    let server: URL
    private let token: String?
    private let transport: any HTTPTransport

    init(server: URL, token: String?, transport: any HTTPTransport = ServerAPI.session) {
        self.server = server
        self.token = token
        self.transport = transport
    }

    /// Stock has to be current, so nothing is cached.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        return URLSession(configuration: configuration)
    }()

    /// The one call that works without a session.
    func exchange(_ request: LoginExchange) async throws -> Session {
        try await call("POST", "session", body: request)
    }

    func me() async throws -> User { try await call("GET", "me") }
    func signOut() async throws { _ = try await perform("DELETE", "session") }
    func stock() async throws -> Stock { try await call("GET", "stock") }

    func createLocation(_ location: Location) async throws -> Location {
        try await call("POST", "locations", body: location)
    }

    func parents(matching query: String) async throws -> [ParentSummary] {
        try await call("GET", "parents", query: [URLQueryItem(name: "query", value: query)])
    }

    func parent(_ id: UUID) async throws -> ParentDetail { try await call("GET", "parents/\(id)") }

    func createParent(_ request: ParentCreate) async throws -> ParentSummary {
        try await call("POST", "parents", body: request)
    }

    func updateParent(_ id: UUID, _ request: ParentUpdate) async throws -> ParentSummary {
        try await call("PUT", "parents/\(id)", body: request)
    }

    func mergeParent(_ id: UUID, _ request: ParentMerge) async throws -> ParentSummary {
        try await call("POST", "parents/\(id)/merge", body: request)
    }

    func products() async throws -> ProductList { try await call("GET", "products") }
    func deleteParent(_ id: UUID, productCount: Int) async throws {
        _ = try await perform("DELETE", "parents/\(id)", query: [URLQueryItem(name: "product_count", value: "\(productCount)")])
    }
    func deleteProduct(_ id: UUID) async throws { _ = try await perform("DELETE", "products/\(id)") }

    func createProduct(_ request: ProductCreate) async throws -> Product {
        try await call("POST", "products", body: request)
    }

    func updateProduct(_ id: UUID, _ request: ProductUpdate) async throws -> Product {
        try await call("PATCH", "products/\(id)", body: request)
    }

    func addBarcode(_ barcode: Barcode, to productId: UUID) async throws -> Product {
        try await call("POST", "products/\(productId)/barcodes", body: barcode)
    }

    func lookUp(_ code: String) async throws -> BarcodeLookup {
        try await call("GET", "barcodes/\(code)")
    }

    func picture(at path: String) async throws -> Data {
        // The path comes from the server, but the token must never go anywhere else.
        guard path.hasPrefix("/api/v1/pictures/") else { throw APIError.unexpectedResponse(status: 0) }
        return try await perform("GET", String(path.dropFirst("/api/v1/".count)))
    }

    func send(_ event: EventRequest) async throws -> EventResult {
        try await call("POST", "events", body: event)
    }

    func history(before: UUID?) async throws -> History {
        try await call("GET", "events", query: before.map { [URLQueryItem(name: "before", value: "\($0)")] } ?? [])
    }

    func inbox() async throws -> [InboxItem] { try await call("GET", "inbox") }

    func addToInbox(_ request: InboxCreate) async throws -> InboxItem {
        try await call("POST", "inbox", body: request)
    }

    func resolveInboxItem(_ id: UUID, _ request: InboxResolve) async throws -> EventResult {
        try await call("POST", "inbox/\(id)/resolve", body: request)
    }

    func discardInboxItem(_ id: UUID) async throws { _ = try await perform("DELETE", "inbox/\(id)") }

    private func call<Response: Decodable>(
        _ method: String, _ path: String, query: [URLQueryItem] = [], body: (any Encodable)? = nil
    ) async throws -> Response {
        let data = try await perform(method, path, query: query, body: body)
        return try JSONDecoder.tinkeeper.decode(Response.self, from: data)
    }

    private func perform(
        _ method: String, _ path: String, query: [URLQueryItem] = [], body: (any Encodable)? = nil
    ) async throws -> Data {
        var url = server.appending(path: "api/v1/" + path)
        if !query.isEmpty { url.append(queryItems: query) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = try JSONEncoder.tinkeeper.encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError {
            throw APIError.unreachable(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard !(200..<300).contains(status) else { return data }
        guard let answer = try? JSONDecoder.tinkeeper.decode(ErrorResponse.self, from: data) else {
            throw APIError.unexpectedResponse(status: status)
        }
        if answer.error.code == "not_signed_in" { throw APIError.signedOut }
        throw APIError.rejected(code: answer.error.code, message: answer.error.message)
    }
}

extension ServerAPI: ReceiptsAPI {
    func canReadReceipts() async -> Bool {
        do {
            let _: [ReceiptSummary] = try await call("GET", "receipts")
            return true
        } catch {
            return false
        }
    }

    func readReceipt(_ request: ReceiptCreate) async throws -> ReceiptDetail {
        try await call("POST", "receipts", body: request)
    }

    func receipt(_ id: UUID) async throws -> ReceiptDetail { try await call("GET", "receipts/\(id)") }

    func openReceipts() async throws -> [ReceiptSummary] { try await call("GET", "receipts") }

    func putIn(_ request: ReceiptPutIn, on receiptId: UUID) async throws -> ReceiptDetail {
        try await call("POST", "receipts/\(receiptId)/put-in", body: request)
    }

    func setNotFood(_ isNotFood: Bool, line lineId: UUID, on receiptId: UUID) async throws -> ReceiptDetail {
        try await call(isNotFood ? "POST" : "DELETE", "receipts/\(receiptId)/lines/\(lineId)/not-food")
    }
}

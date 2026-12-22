import Foundation

/// Everything the app asks of the server. ``ServerAPI`` is the real one, ``ExampleAPI`` answers
/// from the example files for previews, tests and work without a server.
nonisolated protocol TinkeeperAPI: Sendable {
    func me() async throws -> User
    func signOut() async throws

    func stock() async throws -> Stock
    func createLocation(_ location: Location) async throws -> Location

    /// Includes parents without stock. An empty query returns all of them.
    func parents(matching query: String) async throws -> [ParentSummary]
    func parent(_ id: UUID) async throws -> ParentDetail
    func createParent(_ request: ParentCreate) async throws -> ParentSummary
    func updateParent(_ id: UUID, _ request: ParentUpdate) async throws -> ParentSummary

    /// Moves all products to another parent and removes this one. Returns the other one.
    func mergeParent(_ id: UUID, _ request: ParentMerge) async throws -> ParentSummary

    func createProduct(_ request: ProductCreate) async throws -> Product
    func updateProduct(_ id: UUID, _ request: ProductUpdate) async throws -> Product
    func addBarcode(_ barcode: Barcode, to productId: UUID) async throws -> Product

    func lookUp(_ code: String) async throws -> BarcodeLookup
    func picture(at path: String) async throws -> Data

    func send(_ event: EventRequest) async throws -> EventResult
    func history(before: UUID?) async throws -> History

    func inbox() async throws -> [InboxItem]
    func addToInbox(_ request: InboxCreate) async throws -> InboxItem
    func resolveInboxItem(_ id: UUID, _ request: InboxResolve) async throws -> EventResult
    func discardInboxItem(_ id: UUID) async throws
}

nonisolated enum APIError: LocalizedError, Equatable {
    /// The server said no. `code` is one of the server's `ErrorCode` values.
    case rejected(code: String, message: String)
    case signedOut
    /// Whether the request arrived is not known. Send it again with the same id.
    case unreachable(String)
    case unexpectedResponse(status: Int)

    var errorDescription: String? {
        switch self {
        case let .rejected(_, message): message
        case .signedOut: "You are signed out."
        case let .unreachable(reason): "The server cannot be reached. \(reason)"
        case let .unexpectedResponse(status): "The server gave an unexpected answer (\(status))."
        }
    }
}

nonisolated extension JSONDecoder {
    static var tinkeeper: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

nonisolated extension JSONEncoder {
    static var tinkeeper: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

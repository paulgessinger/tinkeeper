import Foundation

/// Everything the pages ask for. ``LocalAPI`` is the real one, with and without a server. ``ExampleAPI`` answers from the
/// example files, for previews and tests.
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

    /// Everything, also what Home hides.
    func products() async throws -> ProductList
    /// With its products, but only if it has this many. Deleting something again does no harm.
    func deleteParent(_ id: UUID, productCount: Int) async throws
    func deleteProduct(_ id: UUID) async throws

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

/// With a server, only its administrators change locations, on the web.
nonisolated protocol LocationsAPI: TinkeeperAPI {
    func renameLocation(_ location: Location) async throws
    /// Only possible if it was never used.
    func deleteLocation(_ id: UUID) async throws
}

nonisolated enum APIError: LocalizedError, Equatable {
    /// The server said no. `code` is one of the server's `ErrorCode` values.
    case rejected(code: String, message: String)
    case signedOut
    /// Whether the request arrived is not known. Send it again with the same id.
    case unreachable(String)
    case unexpectedResponse(status: Int)

    /// Of a refusal
    var code: String? { if case let .rejected(code, _) = self { code } else { nil } }

    var isUnreachable: Bool { if case .unreachable = self { true } else { false } }

    /// Whether the request may have been carried out. Something between the app and the server can answer for it.
    var isUnsure: Bool {
        switch self {
        case .unreachable: true
        case let .unexpectedResponse(status): status >= 500
        case .rejected, .signedOut: false
        }
    }

    var errorDescription: String? {
        switch self {
        case let .rejected(code, message): String(localized: Self.text(for: code, message: message))
        case .signedOut: String(localized: .errorSignedOut)
        case let .unreachable(reason): String(localized: .errorUnreachable(reason: reason))
        case let .unexpectedResponse(status): String(localized: .errorUnexpected(status: "\(status)"))
        }
    }

    /// The server only knows English, so its message is a last resort. A script checks that every code is here.
    private static func text(for code: String, message: String) -> LocalizedStringResource {
        switch code {
        case "invalid_barcode": .errorBarcodeInvalid
        case "not_signed_in": .errorSignedOut
        case "not_admin": .errorNotAdmin
        case "not_found": .errorNotFound
        case "not_enough_stock": .errorNotEnoughStock
        case "still_in_stock": .errorStillInStock
        case "products_changed": .errorProductsChanged
        case "already_undone": .errorAlreadyUndone
        case "cannot_undo": .errorCannotUndo
        case "name_taken": .errorNameTaken
        // Only the rules on the phone say this so far.
        case "location_in_use": .errorLocationInUse
        case "barcode_taken": .errorBarcodeTaken
        case "line_done": .errorLineDone
        case "already_resolved": .scanAlreadySorted
        case "login_failed": .signinFailed
        case "internal": .errorInternal
        // These should not happen, so what the server says is of use to whoever looks for the reason.
        case "invalid_request", "id_reused": .errorRefused(reason: message)
        default: .errorRefused(reason: message)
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

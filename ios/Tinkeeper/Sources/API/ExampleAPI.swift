#if DEBUG
import Foundation

/// Answers from `api/examples`, always the same, and stores nothing.
nonisolated struct ExampleAPI: TinkeeperAPI {
    static func load<T: Decodable>(_ name: String, as type: T.Type = T.self) throws -> T {
        guard let url = Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "examples") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try JSONDecoder.tinkeeper.decode(T.self, from: Data(contentsOf: url))
    }

    func me() async throws -> User { try Self.load("session", as: Session.self).user }
    func signOut() async throws {}
    func stock() async throws -> Stock { try Self.load("stock") }
    func createLocation(_ location: Location) async throws -> Location { location }
    func renameLocation(_ location: Location) async throws {}
    func deleteLocation(_ id: UUID) async throws {}

    func parents(matching query: String) async throws -> [ParentSummary] {
        try await stock().parents.filter { query.isEmpty || $0.name.localizedStandardContains(query) }
    }

    func parent(_ id: UUID) async throws -> ParentDetail { try Self.load("parent") }

    func createParent(_ request: ParentCreate) async throws -> ParentSummary {
        ParentSummary(
            id: request.id, name: request.name, count: 0, minimum: request.minimum,
            isLow: request.minimum != nil, defaultLocationId: request.defaultLocationId,
            asksForExpiry: request.asksForExpiry, asksForWeight: request.asksForWeight, locationIds: [], nextExpiry: nil,
            packages: [])
    }

    func updateParent(_ id: UUID, _ request: ParentUpdate) async throws -> ParentSummary {
        var parent = try await parent(id).parent
        parent.name = request.name
        parent.minimum = request.minimum
        parent.defaultLocationId = request.defaultLocationId
        parent.asksForExpiry = request.asksForExpiry
        parent.asksForWeight = request.asksForWeight
        return parent
    }

    func mergeParent(_ id: UUID, _ request: ParentMerge) async throws -> ParentSummary { try await parent(id).parent }

    func products() async throws -> ProductList { try Self.load("products") }
    func deleteParent(_ id: UUID, productCount: Int) async throws {}
    func deleteProduct(_ id: UUID) async throws {}

    func createProduct(_ request: ProductCreate) async throws -> Product {
        Product(
            id: request.id, parent: ParentRef(id: request.parentId, name: "Example"), info: request.edits,
            displayName: request.edits.name ?? "Example", editedFields: [],
            barcodes: request.barcode.map { [$0] } ?? [], count: 0, lots: [])
    }

    func updateProduct(_ id: UUID, _ request: ProductUpdate) async throws -> Product { try knownProduct() }
    func addBarcode(_ barcode: Barcode, to productId: UUID) async throws -> Product { try knownProduct() }

    /// Known, found, not found or of a shop, for the codes in the example files.
    func lookUp(_ code: String) async throws -> BarcodeLookup {
        for name in ["lookup-known", "lookup-found"] {
            let lookup = try Self.load(name, as: BarcodeLookup.self)
            if lookup.code == code { return lookup }
        }
        return BarcodeLookup(
            code: code, status: ScannedCode.isShopInternal(code) ? .shopInternal : .notFound, itemsPerScan: 1, product: nil, info: nil, suggestedParent: nil)
    }

    func picture(at path: String) async throws -> Data { throw APIError.unexpectedResponse(status: 404) }
    func send(_ event: EventRequest) async throws -> EventResult {
        Self.mark(event)
        return try Self.load("event-result")
    }
    func history(before: UUID?) async throws -> History { try Self.load("history") }
    func inbox() async throws -> [InboxItem] { try Self.load("inbox") }
    func addToInbox(_ request: InboxCreate) async throws -> InboxItem {
        InboxItem(
            id: request.id, code: request.code, scans: request.scans, locationId: request.locationId,
            expiresOn: request.expiresOn, info: nil, userName: "Demo", createdAt: .now)
    }

    func resolveInboxItem(_ id: UUID, _ request: InboxResolve) async throws -> EventResult {
        try Self.load("event-result")
    }

    func discardInboxItem(_ id: UUID) async throws {}

    private func knownProduct() throws -> Product {
        guard let product = try Self.load("lookup-known", as: BarcodeLookup.self).product else {
            throw CocoaError(.coderValueNotFound)
        }
        return product
    }
}
#endif

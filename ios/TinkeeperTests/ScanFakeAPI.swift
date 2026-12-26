import Foundation
@testable import Tinkeeper

/// Stands in for ``LocalAPI``, and can be made to fail.
@MainActor
final class FakeAPI: nonisolated TinkeeperAPI {
    enum Failure {
        /// Did not arrive.
        case lost
        /// Was stored, but the answer did not come back.
        case answerLost
        case rejected(String)
        case signedOut
    }

    enum Call: String { case stock, parents, parent, createParent, createProduct, updateProduct, addBarcode, lookUp, send, inbox, addToInbox, resolve, discard, products, deleteParent, deleteProduct }

    let pantry = Location(id: UUID(), name: "Pantry"), cellar = Location(id: UUID(), name: "Cellar")
    private(set) var parentsById: [UUID: ParentSummary] = [:]
    private(set) var productsById: [UUID: Product] = [:]
    private(set) var lots: [Lot] = []
    var lookups: [String: BarcodeLookup] = [:]
    private(set) var inboxItems: [InboxItem] = []
    private var events: [UUID: (request: EventRequest, lotId: UUID, delta: Int)] = [:]
    private var undone: Set<UUID> = []
    /// What was in an item before something was taken out of it.
    private var parts: [UUID: Part?] = [:]
    /// Receipt lines that were put in, with the "add" that did it. Undoing it opens the line again.
    private(set) var doneLines: [UUID: UUID] = [:]
    private var deletedIds: Set<UUID> = []

    private(set) var sent: [EventRequest] = []
    private(set) var log: [Call] = []
    private(set) var inboxRequests: [InboxCreate] = []
    private(set) var parentRequests: [ParentCreate] = []
    private(set) var productRequests: [ProductCreate] = []
    private(set) var productUpdates: [ProductUpdate] = []
    private(set) var resolveRequests: [InboxResolve] = []
    /// Taken in order, one per call. Nil lets a call through.
    var failures: [Call: [Failure?]] = [:]
    /// Nothing arrives.
    var isUnreachable = false
    /// Newest first.
    var historyEvents: [StockEvent] = []
    /// What was asked to be deleted, in order.
    private(set) var deletions: [UUID] = []
    private(set) var loadedParents: [UUID] = []
    /// Answers wait until ``release()``.
    var isHeld = false
    private var held: [CheckedContinuation<Void, Never>] = []

    // MARK: Setting up

    @discardableResult
    func addProduct(
        _ name: String, code: String, parent: String = "Parent", asksForExpiry: Bool = false,
        asksForWeight: Bool = false, asksForAmount: Bool = false, size: Size? = nil, itemsPerScan: Int = 1,
        lots counts: [(Location, String?, Int)] = []
    ) -> Product {
        let known = parentsById.values.first { $0.name == parent }
            ?? addParent(
                parent, asksForExpiry: asksForExpiry, asksForWeight: asksForWeight, asksForAmount: asksForAmount)
        let product = Product(
            id: UUID(), parent: ParentRef(id: known.id, name: parent), info: ProductInfo(name: name, size: size), displayName: name,
            editedFields: [], barcodes: [Barcode(code: code, itemsPerScan: itemsPerScan)], count: 0, lots: [])
        productsById[product.id] = product
        for (location, date, count) in counts {
            lots.append(Lot(
                id: UUID(), productId: product.id, locationId: location.id, expiresOn: date.flatMap { LocalDate($0) }, count: count))
        }
        return product
    }

    @discardableResult
    func addParent(
        _ name: String, minimum: Minimum? = nil, asksForExpiry: Bool = false, asksForWeight: Bool = false,
        asksForAmount: Bool = false
    ) -> ParentSummary {
        let parent = ParentSummary(
            id: UUID(), name: name, count: 0, minimum: minimum, isLow: false, defaultLocationId: pantry.id,
            asksForExpiry: asksForExpiry, asksForWeight: asksForWeight, asksForAmount: asksForAmount, locationIds: [], nextExpiry: nil, packages: [])
        parentsById[parent.id] = parent
        return parent
    }

    func addWaiting(_ code: String, scans: Int = 1, info: ProductInfo? = nil, expiresOn: LocalDate? = nil) {
        inboxItems.append(InboxItem(
            id: UUID(), code: code, scans: scans, locationId: nil, expiresOn: expiresOn, info: info, userName: "A", createdAt: .now))
    }

    func unknown(_ code: String, _ status: BarcodeLookup.Status, info: ProductInfo? = nil, suggested: ParentSummary? = nil) {
        lookups[code] = BarcodeLookup(
            code: code, status: status, itemsPerScan: 1, product: nil, info: info,
            suggestedParent: suggested.map { ParentRef(id: $0.id, name: $0.name) })
    }

    func ask(forWeightOf parent: UUID) { parentsById[parent]?.asksForWeight = true }

    /// To another parent product, as from its page.
    func move(_ product: Product, to parent: ParentSummary) {
        productsById[product.id]?.parent = ParentRef(id: parent.id, name: parent.name)
    }

    func count(of product: Product) -> Int { stockLots(of: product).reduce(0) { $0 + $1.count } }
    func stockLots(of product: Product) -> [Lot] { lots.filter { $0.productId == product.id && $0.count > 0 } }
    func removeAll(of product: Product) { lots.indices.forEach { if lots[$0].productId == product.id { lots[$0].count = 0 } } }

    /// The oldest one that waits.
    func releaseFirst() {
        if !held.isEmpty { held.removeFirst().resume() }
    }

    func release() {
        isHeld = false
        held.forEach { $0.resume() }
        held = []
    }

    // MARK: Failing

    private func perform<T>(_ call: Call, _ work: () throws -> T) async throws -> T {
        log.append(call)
        if isHeld { await withCheckedContinuation { held.append($0) } }
        await Task.yield()
        if isUnreachable { throw APIError.unreachable("No answer.") }
        let failure = failures[call].flatMap { $0.isEmpty ? nil : $0[0] }
        if failures[call]?.isEmpty == false { failures[call]?.removeFirst() }
        switch failure {
        case .lost: throw APIError.unreachable("No answer.")
        case let .rejected(code): throw rejected(code)
        case .signedOut: throw APIError.signedOut
        case .answerLost:
            _ = try work()
            throw APIError.unreachable("No answer.")
        case nil: return try work()
        }
    }

    private func rejected(_ code: String) -> APIError { .rejected(code: code, message: code) }

    // MARK: The contract

    @MainActor func me() async throws -> User { User(id: UUID(), name: "A", isAdmin: false) }
    @MainActor func signOut() async throws {}
    @MainActor func createLocation(_ location: Location) async throws -> Location { location }
    @MainActor func renameLocation(_ location: Location) async throws {}
    @MainActor func deleteLocation(_ id: UUID) async throws {}
    @MainActor func updateParent(_ id: UUID, _ request: ParentUpdate) async throws -> ParentSummary { throw rejected("not_implemented") }
    @MainActor func mergeParent(_ id: UUID, _ request: ParentMerge) async throws -> ParentSummary { throw rejected("not_implemented") }
    @MainActor func picture(at path: String) async throws -> Data { throw rejected("not_found") }
    @MainActor func history(before: UUID?) async throws -> History {
        if isUnreachable { throw APIError.unreachable("No answer.") }
        return History(events: historyEvents, nextBefore: nil)
    }

    @MainActor func stock() async throws -> Stock {
        try await perform(.stock) {
            Stock(parents: [], useSoon: [], locations: [pantry, cellar], inboxCount: inboxItems.count)
        }
    }

    @MainActor func parents(matching query: String) async throws -> [ParentSummary] {
        try await perform(.parents) {
            parentsById.values.filter { query.isEmpty || $0.name.localizedStandardContains(query) }.map { summary($0.id) }
        }
    }

    @MainActor func parent(_ id: UUID) async throws -> ParentDetail {
        loadedParents.append(id)
        return try await perform(.parent) {
            guard parentsById[id] != nil else { throw rejected("not_found") }
            let products = productsById.values.filter { $0.parent.id == id }.map(current)
            return ParentDetail(parent: summary(id), products: products, lastEvent: nil)
        }
    }

    @MainActor func createParent(_ request: ParentCreate) async throws -> ParentSummary {
        parentRequests.append(request)
        return try await perform(.createParent) {
            if let known = parentsById[request.id] {
                guard known.name == request.name else { throw rejected("id_reused") }
                return known
            }
            guard !parentsById.values.contains(where: { $0.name.lowercased() == request.name.lowercased() }) else {
                throw rejected("name_taken")
            }
            let parent = ParentSummary(
                id: request.id, name: request.name, count: 0, minimum: request.minimum, isLow: false,
                defaultLocationId: request.defaultLocationId, asksForExpiry: request.asksForExpiry,
                asksForWeight: request.asksForWeight, locationIds: [], nextExpiry: nil, packages: [])
            parentsById[parent.id] = parent
            return parent
        }
    }

    @MainActor func createProduct(_ request: ProductCreate) async throws -> Product {
        productRequests.append(request)
        return try await perform(.createProduct) {
            if let known = productsById[request.id] { return known }
            guard let parent = parentsById[request.parentId] else { throw rejected("not_found") }
            if let code = request.barcode?.code, product(with: code) != nil { throw rejected("barcode_taken") }
            let product = Product(
                id: request.id, parent: ParentRef(id: parent.id, name: parent.name), info: request.edits,
                displayName: request.edits.name ?? parent.name, editedFields: [],
                barcodes: request.barcode.map { [$0] } ?? [], count: 0, lots: [])
            productsById[product.id] = product
            return product
        }
    }

    @MainActor func updateProduct(_ id: UUID, _ request: ProductUpdate) async throws -> Product {
        productUpdates.append(request)
        return try await perform(.updateProduct) {
            guard let product = productsById[id] else { throw rejected("not_found") }
            return product
        }
    }

    @MainActor func addBarcode(_ barcode: Barcode, to productId: UUID) async throws -> Product {
        try await perform(.addBarcode) {
            if let owner = product(with: barcode.code), owner.id != productId { throw rejected("barcode_taken") }
            productsById[productId]?.barcodes.removeAll { $0.code == barcode.code }
            productsById[productId]?.barcodes.append(barcode)
            return try productsById[productId] ?? { throw rejected("not_found") }()
        }
    }

    @MainActor func products() async throws -> ProductList {
        try await perform(.products) {
            ProductList(parents: parentsById.values.sorted { $0.name < $1.name }.map { parent in
                ParentProducts(
                    parent: summary(parent.id),
                    products: productsById.values.filter { $0.parent.id == parent.id }.sorted { $0.displayName < $1.displayName }
                        .map(current))
            })
        }
    }

    @MainActor func deleteParent(_ id: UUID, productCount: Int) async throws {
        deletions.append(id)
        try await perform(.deleteParent) {
            guard !deletedIds.contains(id) else { return }
            guard parentsById[id] != nil else { throw rejected("not_found") }
            guard summary(id).count == 0 else { throw rejected("still_in_stock") }
            guard productsById.values.count(where: { $0.parent.id == id }) == productCount else {
                throw rejected("products_changed")
            }
            for product in productsById.values where product.parent.id == id { productsById[product.id] = nil }
            parentsById[id] = nil
            deletedIds.insert(id)
        }
    }

    @MainActor func deleteProduct(_ id: UUID) async throws {
        deletions.append(id)
        try await perform(.deleteProduct) {
            guard !deletedIds.contains(id) else { return }
            guard let product = productsById[id] else { throw rejected("not_found") }
            guard count(of: product) == 0 else { throw rejected("still_in_stock") }
            productsById[id] = nil
            deletedIds.insert(id)
        }
    }

    @MainActor func lookUp(_ code: String) async throws -> BarcodeLookup {
        try await perform(.lookUp) {
            if let product = product(with: code) {
                return BarcodeLookup(
                    code: code, status: .known, itemsPerScan: product.barcodes.first { $0.code == code }!.itemsPerScan,
                    product: current(product), info: nil, suggestedParent: nil)
            }
            return lookups[code] ?? BarcodeLookup(
                code: code, status: .notFound, itemsPerScan: 1, product: nil, info: nil, suggestedParent: nil)
        }
    }

    @MainActor func send(_ event: EventRequest) async throws -> EventResult {
        sent.append(event)
        return try await perform(.send) { try record(event) }
    }

    @MainActor func inbox() async throws -> [InboxItem] { try await perform(.inbox) { inboxItems } }

    @MainActor func addToInbox(_ request: InboxCreate) async throws -> InboxItem {
        inboxRequests.append(request)
        return try await perform(.addToInbox) {
            if let known = inboxItems.first(where: { $0.id == request.id }) { return known }
            let item = InboxItem(
                id: request.id, code: request.code, scans: request.scans, locationId: request.locationId,
                expiresOn: request.expiresOn, info: lookups[request.code]?.info, userName: "A", createdAt: .now)
            inboxItems.append(item)
            return item
        }
    }

    @MainActor func resolveInboxItem(_ id: UUID, _ request: InboxResolve) async throws -> EventResult {
        resolveRequests.append(request)
        return try await perform(.resolve) {
            if let known = events[request.eventId] { return result(request.eventId, known.lotId, replayed: true) }
            guard let item = inboxItems.first(where: { $0.id == id }) else { throw rejected("already_resolved") }
            guard let barcode = productsById[request.productId]?.barcodes.first(where: { $0.code == item.code }) else {
                throw rejected("invalid_request")
            }
            inboxItems.removeAll { $0.id == id }
            return try record(.add(
                id: request.eventId, productId: request.productId, locationId: request.locationId,
                expiresOn: request.expiresOn, weight: request.weight, count: item.scans * barcode.itemsPerScan))
        }
    }

    @MainActor func discardInboxItem(_ id: UUID) async throws {
        try await perform(.discard) {
            guard inboxItems.contains(where: { $0.id == id }) else { throw rejected("not_found") }
            inboxItems.removeAll { $0.id == id }
        }
    }

    private func record(_ event: EventRequest) throws -> EventResult {
        if let known = events[event.id] {
            guard known.request == event else { throw rejected("id_reused") }
            return result(event.id, known.lotId, replayed: true)
        }
        let index: Int
        let delta: Int
        switch event {
        case let .add(_, productId, locationId, expiresOn, weight, _, count, receipt):
            if let receipt, doneLines[receipt.lineId] != nil { throw rejected("line_done") }
            if let known = lots.firstIndex(where: {
                $0.productId == productId && $0.locationId == locationId && $0.expiresOn == expiresOn
                    && $0.weight == weight
            }) {
                index = known
            } else {
                lots.append(Lot(
                    id: UUID(), productId: productId, locationId: locationId, expiresOn: expiresOn, weight: weight, count: 0))
                index = lots.count - 1
            }
            delta = count
        case let .use(_, lotId, _, amount?):
            return try take(amount, of: lotId, by: event)
        case let .use(_, lotId, count, nil), let .discard(_, lotId, count, _):
            index = lots.firstIndex { $0.id == lotId }!
            delta = -count
        case .move, .setExpiry, .setWeight, .setLeft:
            throw rejected("not_implemented")
        case let .correct(_, lotId, difference):
            index = lots.firstIndex { $0.id == lotId }!
            delta = difference
        case let .undo(_, eventId) where parts[eventId] != nil:
            return try putBack(eventId, by: event)
        case let .undo(_, eventId):
            guard let old = events[eventId] else { throw rejected("not_found") }
            guard !undone.contains(eventId) else { throw rejected("already_undone") }
            index = lots.firstIndex { $0.id == old.lotId }!
            delta = -old.delta
        }
        guard lots[index].count + delta >= 0 else {
            if case .undo = event { throw rejected("cannot_undo") }
            throw rejected("not_enough_stock")
        }
        if case let .undo(_, eventId) = event {
            undone.insert(eventId)
            doneLines = doneLines.filter { $0.value != eventId }
        }
        if case let .add(id, _, _, _, _, _, _, receipt?) = event { doneLines[receipt.lineId] = id }
        lots[index].count += delta
        events[event.id] = (event, lots[index].id, delta)
        return result(event.id, lots[index].id, replayed: false)
    }

    /// Only for a single item.
    private func take(_ amount: Part, of lotId: UUID, by event: EventRequest) throws -> EventResult {
        let index = lots.firstIndex { $0.id == lotId }!
        let held = lots[index].held(in: productsById[lots[index].productId]!)!
        guard lots[index].count == 1, held.value >= amount.value else { throw rejected("not_enough_stock") }
        parts[event.id] = lots[index].left
        lots[index].count = 0
        guard held != amount else {
            events[event.id] = (event, lotId, -1)
            return result(event.id, lotId, replayed: false)
        }
        // Another lot, as what is left is part of what makes it unique.
        let old = lots[index], left = Part(value: held.value - amount.value, unit: held.unit)
        lots.append(Lot(
            id: UUID(), productId: old.productId, locationId: old.locationId, expiresOn: old.expiresOn, weight: old.weight,
            left: left, count: 1))
        events[event.id] = (event, lots[lots.count - 1].id, 0)
        return result(event.id, lots[lots.count - 1].id, replayed: false, left: left, gone: old)
    }

    private func putBack(_ eventId: UUID, by event: EventRequest) throws -> EventResult {
        guard undone.insert(eventId).inserted else { throw rejected("already_undone") }
        let index = lots.firstIndex { $0.id == events[eventId]!.lotId }!
        lots[index].left = parts[eventId]!
        lots[index].count = 1
        events[event.id] = (event, lots[index].id, 0)
        return result(event.id, lots[index].id, replayed: false, left: lots[index].left)
    }

    private func result(_ id: UUID, _ lotId: UUID, replayed: Bool, left: Part? = nil, gone: Lot? = nil) -> EventResult {
        let lot = lots.first { $0.id == lotId }!, product = productsById[lot.productId]!
        return EventResult(
            event: StockEvent(
                id: id, type: .add, productId: product.id, productName: product.displayName, parent: product.parent,
                delta: events[id]?.delta ?? 0, left: left, userName: "A", createdAt: .now, undoes: nil, undoneBy: nil),
            replayed: replayed, lots: [gone.map { Lot(
                id: $0.id, productId: $0.productId, locationId: $0.locationId, expiresOn: $0.expiresOn, count: 0) }, lot]
                .compactMap(\.self), parent: summary(product.parent.id))
    }

    private func product(with code: String) -> Product? {
        productsById.values.first { $0.barcodes.contains { $0.code == code } }
    }

    private func current(_ product: Product) -> Product {
        var product = product
        product.lots = stockLots(of: product)
        product.count = count(of: product)
        return product
    }

    private func summary(_ id: UUID) -> ParentSummary {
        var parent = parentsById[id]!
        let products = productsById.values.filter { $0.parent.id == id }
        parent.productCount = products.count
        parent.count = products.reduce(0) { $0 + count(of: $1) }
        return parent
    }
}

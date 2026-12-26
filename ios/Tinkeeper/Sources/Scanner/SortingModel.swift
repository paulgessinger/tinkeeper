import Foundation
import Observation

/// Sorts out unknown products: gives each a parent product and puts it into the stock.
@Observable
final class SortingModel {
    enum Phase: Equatable { case loading, ready, failed(String) }

    private(set) var phase = Phase.loading
    private(set) var entries: [SortEntry] = []
    private(set) var locations: [Location]

    let api: any TinkeeperAPI
    let photos: PackagePhotos
    /// Replaced in tests.
    @ObservationIgnored var read: (PackagePhoto, [String]) async -> ProductInfo? = {
        await PackageText.read($0, brands: $1)
    }
    /// Nil for everything in the inbox.
    private let scanned: [InboxItem]?
    /// Chosen beforehand for the first of them, unless it turns out to be known.
    private let parentOfFirst: ParentSummary?
    /// The line of a receipt that the one thing without a barcode puts in.
    private var receipt: ReceiptMark?

    /// All waiting items.
    init(api: any TinkeeperAPI, photos: PackagePhotos = PackagePhotos()) {
        self.api = api
        self.photos = photos
        scanned = nil
        parentOfFirst = nil
        locations = []
    }

    /// The products just scanned, together with older items that have the same barcode.
    init(
        api: any TinkeeperAPI, scanned: [InboxItem], locations: [Location], parentOfFirst: ParentSummary? = nil,
        photos: PackagePhotos = PackagePhotos()
    ) {
        self.api = api
        self.photos = photos
        self.scanned = scanned
        self.parentOfFirst = parentOfFirst
        self.locations = locations
    }

    /// One thing without a usable barcode: of this parent product, which then cannot be changed, or of a new one.
    init(
        api: any TinkeeperAPI, byHand count: Int, expiresOn: LocalDate? = nil, weight: Int? = nil,
        locations: [Location], parent: ParentSummary? = nil, newParentName: String? = nil, receipt: ReceiptMark? = nil
    ) {
        self.receipt = receipt
        self.api = api
        photos = PackagePhotos()
        scanned = []
        parentOfFirst = nil
        self.locations = locations
        let entry = SortEntry(byHand: count, expiresOn: expiresOn, readWeight: weight)
        entries = [entry]
        if let parent {
            choose(parent, products: [], for: entry)
            entry.isParentGiven = true
        } else if let newParentName {
            chooseNewParent(for: entry, named: newParentName)
        }
        // There is nothing to load otherwise.
        if !locations.isEmpty { phase = .ready }
    }

    var waiting: [SortEntry] { entries.filter { $0.state == .waiting || $0.state == .skipped } }
    /// The one to show when going through them one by one.
    var current: SortEntry? {
        entries.first { $0.state == .waiting || $0.parentToRename != nil }
    }

    func load() async {
        if entries.isEmpty { phase = .loading }
        do {
            if locations.isEmpty {
                locations = try await api.stock().locations
                // Needs one to start with.
                for entry in entries where entry.parent == .new { chooseNewParent(for: entry) }
            }
            if entries.first?.code != nil || entries.isEmpty { merge(try await waitingItems()) }
            phase = .ready
        } catch {
            // What is already shown stays usable.
            if entries.isEmpty || locations.isEmpty { phase = .failed(error.localizedDescription) }
        }
    }

    private func waitingItems() async throws -> [InboxItem] {
        guard let scanned else { return try await api.inbox() }
        guard let all = try? await api.inbox() else { return scanned }
        // The server's copy may have learned more about a product since.
        let codes = Set(scanned.map(\.code))
        let current = all.filter { codes.contains($0.code) }
        return scanned.map { item in
            guard let newer = current.first(where: { $0.id == item.id }), newer.info != nil else { return item }
            return newer
        } + current.filter { item in !scanned.contains { $0.id == item.id } }
    }

    /// Items with the same barcode are one product. Entries already being saved keep their progress.
    private func merge(_ items: [InboxItem]) {
        var codes: [String] = []
        for item in items where !codes.contains(item.code) { codes.append(item.code) }
        let new = codes.map { code in
            entries.first { $0.code == code && $0.hasStarted && $0.state != .done }
                ?? SortEntry(code: code, items: items.filter { $0.code == code })
        }
        if let scanned {
            for entry in new {
                entry.olderScans = entry.items.reduce(0) { sum, item in
                    scanned.contains { $0.id == item.id } ? sum : sum + item.scans
                }
            }
        }
        entries = new + entries.filter { old in
            old.hasStarted && old.state != .done && !new.contains { $0 === old }
        }
    }

    /// Fills in the form. Without an answer it is filled with what the inbox knows.
    func prepare(_ entry: SortEntry) async {
        guard !entry.isPrepared, let code = entry.code else { return }
        let lookup = try? await api.lookUp(code)
        // A second call may have been faster.
        guard !entry.isPrepared else { return }
        if let lookup, let product = lookup.product {
            await use(product, itemsPerScan: lookup.itemsPerScan, for: entry)
        } else {
            if let lookup {
                entry.isMissingUpstream = lookup.status == .notFound
                entry.info = lookup.info ?? entry.info
                entry.details = ProductDetails(entry.info)
            }
            let given = entry.id == entries.first?.id ? parentOfFirst : nil
            if let id = given?.id ?? lookup?.suggestedParent?.id, let detail = try? await api.parent(id) {
                guard !entry.isPrepared else { return }
                choose(detail.parent, products: detail.products, for: entry)
                entry.isSuggestion = given == nil
            }
        }
        entry.isPrepared = true
    }

    func photo(of entry: SortEntry) -> PackagePhoto? { entry.code.flatMap { photos[$0] } }

    /// The user took a photo so that it is read, which the ones the scanner takes by itself are not. It replaces that one
    /// and fills what is still empty. The form can be used meanwhile.
    func readPhoto(_ photo: PackagePhoto, of entry: SortEntry) async {
        guard !entry.isReadingPhoto, let code = entry.code else { return }
        photos.save(photo, for: code)
        entry.isReadingPhoto = true
        entry.isPhotoUnreadable = false
        defer { entry.isReadingPhoto = false }
        // Those of the household are the most likely ones.
        let brands = (try? await api.products())?.parents.flatMap(\.products).compactMap(\.info.brand) ?? []
        let found = await read(photo, Array(Set(brands)).sorted())
        // Saved or added to another product meanwhile.
        guard !entry.isProductFixed, entry.attachTo == nil else { return }
        guard let found else { entry.isPhotoUnreadable = true; return }
        entry.details.useMissing(from: found, insteadOf: entry.onPhoto)
        entry.onPhoto = found
    }

    // MARK: Choices

    func parents(matching query: String) async throws -> [ParentSummary] {
        try await api.parents(matching: query)
    }

    func choose(_ parent: ParentSummary, for entry: SortEntry) async {
        choose(parent, products: [], for: entry)
        guard let detail = try? await api.parent(parent.id), entry.parent == .existing(parent) else { return }
        entry.siblings = detail.products.filter { $0.parent.id == parent.id }
    }

    private func choose(_ parent: ParentSummary, products: [Product], for entry: SortEntry) {
        entry.parent = .existing(parent)
        entry.isSuggestion = false
        entry.siblings = products
        entry.attachTo = nil
        entry.message = nil
        if !entry.hasChosenLocation { entry.locationId = parent.defaultLocationId }
    }

    func chooseNewParent(for entry: SortEntry, named name: String = "") {
        entry.parent = .new
        entry.isSuggestion = false
        entry.siblings = []
        entry.attachTo = nil
        entry.message = nil
        let known = entry.details.name.trimmed
        if !name.trimmed.isEmpty {
            entry.newParent.name = name.trimmed
        } else if entry.newParent.name.isEmpty {
            entry.newParent.name = known
        }
        if entry.newParent.defaultLocationId == nil {
            entry.newParent.defaultLocationId = entry.locationId ?? locations.first?.id
        }
        if !entry.hasChosenLocation { entry.locationId = entry.newParent.defaultLocationId }
    }

    /// The item goes to the usual place unless the user chose another.
    func setDefaultLocation(_ id: UUID, for entry: SortEntry) {
        entry.newParent.defaultLocationId = id
        if !entry.hasChosenLocation { entry.locationId = id }
    }

    func setLocation(_ id: UUID, for entry: SortEntry) {
        entry.locationId = id
        entry.hasChosenLocation = true
    }

    /// Leaves it in the inbox.
    func skip(_ entry: SortEntry) {
        if entry.state == .waiting { entry.state = .skipped }
    }

    func discard(_ entry: SortEntry) async -> Bool {
        guard !entry.isSaving else { return false }
        entry.isSaving = true
        entry.message = nil
        defer { entry.isSaving = false }
        do {
            for item in entry.items where !entry.resolved.contains(item.id) {
                do {
                    try await api.discardInboxItem(item.id)
                } catch APIError.rejected("not_found", _), APIError.rejected("already_resolved", _) {
                    // Gone already, which is what was wanted.
                }
                entry.resolved.insert(item.id)
            }
            entry.state = .discarded
            if let code = entry.code { photos.remove(code) }
            return true
        } catch {
            entry.message = error.localizedDescription
            return false
        }
    }

    // MARK: Saving

    /// Something changed that the user should see before going on.
    private struct Stop: LocalizedError {
        let reason: LocalizedStringResource?
        var errorDescription: String? { reason.map { String(localized: $0) } }
    }

    /// Parent, product, stock, each skipped if an earlier attempt got that far. False if it stopped,
    /// with the reason in ``SortEntry/message``.
    func save(_ entry: SortEntry) async -> Bool {
        guard !entry.isSaving, entry.state != .done, entry.state != .discarded else { return false }
        if let problem = entry.problem {
            entry.message = String(localized: problem)
            return false
        }
        entry.isSaving = true
        entry.message = nil
        defer { entry.isSaving = false }
        do {
            if entry.product == nil {
                let parent = try await storeParent(of: entry)
                try await storeProduct(of: entry, in: parent)
            }
            try await finishProduct(of: entry)
            try await storeItems(of: entry)
            entry.state = .done
            if let code = entry.code { photos.remove(code) }
            return true
        } catch {
            entry.message = error.localizedDescription
            return false
        }
    }

    private func storeParent(of entry: SortEntry) async throws -> ParentSummary {
        if case let .existing(parent) = entry.parent { return parent }
        let form = entry.newParent
        guard let location = form.defaultLocationId else { throw Stop(reason: entry.problem) }
        let request = entry.parentRequest ?? ParentCreate(
            id: UUID(), name: form.name.trimmed, defaultLocationId: location, minimum: form.minimum?.minimum,
            asksForExpiry: form.asksForExpiry, asksForWeight: form.asksForWeight,
            asksForAmount: form.asksForAmount ?? entry.comesInPieces)
        entry.parentRequest = request
        do {
            let parent = try await api.createParent(request)
            entry.parentRequest = nil
            entry.parent = .existing(parent)
            return parent
        } catch let APIError.rejected(code, message) {
            entry.parentRequest = nil
            guard code == "name_taken" else { throw APIError.rejected(code: code, message: message) }
            guard let existing = StockList.find(request.name, in: try await api.parents(matching: request.name)) else {
                throw APIError.rejected(code: code, message: message)
            }
            await choose(existing, for: entry)
            throw Stop(reason: .sortNameExists(parent: existing.name))
        }
    }

    private func storeProduct(of entry: SortEntry, in parent: ParentSummary) async throws {
        do {
            if let product = entry.attachTo {
                if let code = entry.code {
                    _ = try await api.addBarcode(Barcode(code: code, itemsPerScan: entry.itemsPerScan), to: product.id)
                    entry.storedItemsPerScan = entry.itemsPerScan
                }
                entry.product = product
                entry.hasClearedFields = true
            } else {
                let existing: ParentSummary?
                if let checked = entry.checkedParent, checked.id == parent.id {
                    existing = checked
                } else {
                    existing = try? await api.parent(parent.id).parent
                    entry.checkedParent = existing
                }
                let request = entry.productRequest ?? ProductCreate(
                    id: entry.newProductId, parentId: parent.id,
                    barcode: entry.code.map { Barcode(code: $0, itemsPerScan: entry.itemsPerScan) }, edits: entry.edits)
                entry.productRequest = request
                entry.product = try await api.createProduct(request)
                entry.productRequest = nil
                entry.storedItemsPerScan = request.barcode?.itemsPerScan
                if existing?.productCount == 1 { entry.parentToRename = existing }
            }
        } catch let APIError.rejected(code, message) {
            entry.productRequest = nil
            entry.checkedParent = nil
            guard code == "barcode_taken", let barcode = entry.code else {
                throw APIError.rejected(code: code, message: message)
            }
            let lookup = try await api.lookUp(barcode)
            guard let product = lookup.product else { throw APIError.rejected(code: code, message: message) }
            await use(product, itemsPerScan: lookup.itemsPerScan, for: entry)
            throw Stop(reason: .sortBarcodeExists)
        }
    }

    /// The barcode belongs to this product, so only the items are left to add.
    private func use(_ product: Product, itemsPerScan: Int, for entry: SortEntry) async {
        if let parent = try? await api.parent(product.parent.id).parent { choose(parent, products: [], for: entry) }
        entry.info = product.info
        entry.details = ProductDetails(product.info)
        entry.product = product
        entry.itemsPerScan = itemsPerScan
        entry.storedItemsPerScan = itemsPerScan
        entry.hasClearedFields = true
    }

    private func finishProduct(of entry: SortEntry) async throws {
        guard let product = entry.product else { return }
        if !entry.hasClearedFields {
            let fields = entry.clearedFields
            if !fields.isEmpty { _ = try await api.updateProduct(product.id, ProductUpdate(clear: fields)) }
            entry.hasClearedFields = true
        }
        if let code = entry.code, entry.storedItemsPerScan != entry.itemsPerScan {
            _ = try await api.addBarcode(Barcode(code: code, itemsPerScan: entry.itemsPerScan), to: product.id)
            entry.storedItemsPerScan = entry.itemsPerScan
        }
    }

    private func storeItems(of entry: SortEntry) async throws {
        guard let product = entry.product, let location = entry.locationId else { return }
        for item in entry.items where !entry.resolved.contains(item.id) {
            let request = entry.resolveRequests[item.id] ?? InboxResolve(
                eventId: UUID(), productId: product.id, locationId: location, expiresOn: entry.expiry(of: item),
                weight: entry.itemWeight)
            entry.resolveRequests[item.id] = request
            do {
                entry.lotId = try await api.resolveInboxItem(item.id, request).lots.first?.id ?? entry.lotId
            } catch APIError.rejected("already_resolved", _) {
                // By somebody else. The items are in the stock.
            } catch let error as APIError {
                if case .rejected = error { entry.resolveRequests[item.id] = nil }
                throw error
            }
            entry.resolved.insert(item.id)
        }

        // The inbox adds what was scanned. The user may have corrected that.
        let difference = (entry.scans - entry.items.reduce(0) { $0 + $1.scans }) * (entry.code == nil ? 1 : entry.itemsPerScan)
        guard difference != 0 || entry.stockRequest != nil else { return }
        let request: EventRequest
        if let kept = entry.stockRequest {
            request = kept
        } else if difference > 0 {
            request = .add(
                id: UUID(), productId: product.id, locationId: location, expiresOn: entry.expiresOn,
                weight: entry.itemWeight, count: difference, receipt: entry.code == nil ? receipt : nil)
        } else if let lotId = entry.lotId {
            request = .correct(id: UUID(), lotId: lotId, delta: difference)
        } else {
            return
        }
        entry.stockRequest = request
        do {
            entry.event = try await api.send(request).event
        } catch let error as APIError {
            if case .rejected = error { entry.stockRequest = nil }
            throw error
        }
    }
}

import Foundation
import Synchronization

/// Something from the server, and when it was loaded.
nonisolated struct Saved<Value: Codable & Sendable>: Codable, Sendable {
    let value: Value
    let date: Date
}

nonisolated extension Saved: Equatable where Value: Equatable {}

/// The last known stock, for showing it without a connection. Never used while the server answers.
actor OfflineCopy {
    private struct Content: Codable {
        var stock: Saved<Stock>?
        var history: Saved<History>?
        var user: Saved<User>?
        var parents: [UUID: Saved<ParentDetail>] = [:]
        /// The newest event when ``refresh(from:now:)`` last finished.
        var newestEvent: UUID?
        var isFilled = false
    }

    /// Changes to products, such as names, are not events, so everything is loaded again after this time.
    private static let lifetime: TimeInterval = 24 * 60 * 60
    private static let requestsAtOnce = 4

    private let file: URL
    private let isClosed = Mutex(false)
    private lazy var content = read()
    /// So that an answer from before does not bring them back. Ids are never used again.
    private var removedParents: Set<UUID> = []
    private var removedProducts: Set<UUID> = []

    init(file: URL) {
        self.file = file
    }

    // MARK: Reading

    var stock: Saved<Stock>? { content.stock }
    var history: Saved<History>? { content.history }
    var user: Saved<User>? { content.user }
    func parent(_ id: UUID) -> Saved<ParentDetail>? { content.parents[id] }

    /// As old as the oldest of them. Nil if they were never all loaded.
    func parents(matching query: String) -> Saved<[ParentSummary]>? {
        guard content.isFilled else { return nil }
        let found = content.parents.values.filter { $0.value.parent.name.localizedStandardContains(query) }
        let date = content.parents.values.map(\.date).min() ?? .distantPast
        return Saved(value: found.map(\.value.parent), date: date)
    }

    /// Everything there is, as old as the oldest page. Nil if they were never all loaded.
    var products: Saved<ProductList>? {
        guard content.isFilled else { return nil }
        let pages = content.parents.values
        let parents = pages.map { ParentProducts(parent: $0.value.parent, products: $0.value.products) }
            .sorted { $0.parent.name.localizedStandardCompare($1.parent.name) == .orderedAscending }
        return Saved(value: ProductList(parents: parents), date: pages.map(\.date).min() ?? .distantPast)
    }

    /// Only products of this household are known here.
    func lookUp(_ code: String) -> (lookup: BarcodeLookup, parent: ParentSummary)? {
        let code = ScannedCode.normalised(code)
        for detail in content.parents.values.lazy.map(\.value) {
            for product in detail.products {
                guard let barcode = product.barcodes.first(where: { $0.code == code }) else { continue }
                let lookup = BarcodeLookup(
                    code: code, status: .known, itemsPerScan: barcode.itemsPerScan, product: product, info: nil,
                    suggestedParent: nil)
                return (lookup, detail.parent)
            }
        }
        return nil
    }

    // MARK: Writing

    func save(_ stock: Stock, now: Date = .now) {
        content.stock = Saved(value: stock, date: now)
        removeDeleted()
        write()
    }

    func save(_ history: History, now: Date = .now) {
        content.history = Saved(value: history, date: now)
        removeDeleted()
        write()
    }

    func save(_ user: User, now: Date = .now) {
        content.user = Saved(value: user, date: now)
        write()
    }

    func save(_ parent: ParentDetail, now: Date = .now) {
        content.parents[parent.parent.id] = Saved(value: parent, date: now)
        removeDeleted()
        write()
    }

    /// They were deleted, or are gone for another reason.
    func remove(parents: Set<UUID> = [], products: Set<UUID> = []) {
        removedParents.formUnion(parents)
        removedProducts.formUnion(products)
        removeDeleted()
        write()
    }

    private func removeDeleted() {
        guard !removedParents.isEmpty || !removedProducts.isEmpty else { return }
        for id in removedParents { content.parents[id] = nil }
        for (id, page) in content.parents where page.value.products.contains(where: { removedProducts.contains($0.id) }) {
            var detail = page.value
            detail.products.removeAll { removedProducts.contains($0.id) }
            detail.parent.productCount = detail.products.count
            content.parents[id] = Saved(value: detail, date: page.date)
        }
        if let saved = content.stock {
            var stock = saved.value
            stock.parents.removeAll { removedParents.contains($0.id) }
            content.stock = Saved(value: stock, date: saved.date)
        }
        // It stays, but leads nowhere.
        if let saved = content.history {
            var history = saved.value
            for index in history.events.indices where removedParents.contains(history.events[index].parent.id) {
                history.events[index].parentDeleted = true
            }
            content.history = Saved(value: history, date: saved.date)
        }
    }

    /// Loads the pages of all parent products that may have changed, so that they can be opened without a
    /// connection, and so that their barcodes are known.
    func refresh(from api: any TinkeeperAPI, now: Date = .now) async throws {
        // Before the pages, so that whatever happens meanwhile is loaded again next time.
        let history = try await api.history(before: nil)
        let parents = try await api.parents(matching: "")
        content.history = Saved(value: history, date: now)
        let known = Set(parents.map(\.id))
        content.parents = content.parents.filter { known.contains($0.key) }

        // Some changes leave the summary as it was, such as another expiry date.
        let isGapless = content.isFilled
            && (content.newestEvent == nil || history.events.contains { $0.id == content.newestEvent })
        let touched = Set(history.events.prefix { $0.id != content.newestEvent }.map(\.parent.id))
        var open = parents.filter { parent in
            guard isGapless, !touched.contains(parent.id), let saved = content.parents[parent.id] else { return true }
            return saved.value.parent != parent || now.timeIntervalSince(saved.date) > Self.lifetime
        }.map(\.id)[...]
        defer {
            removeDeleted()
            write()
        }
        try await withThrowingTaskGroup(of: ParentDetail?.self) { group in
            func next() {
                guard let id = open.popFirst() else { return }
                group.addTask {
                    do {
                        return try await api.parent(id)
                    } catch APIError.rejected(code: "not_found", _) {
                        return nil // Deleted or merged into another one meanwhile.
                    }
                }
            }
            for _ in 0..<Self.requestsAtOnce { next() }
            while let answer = try await group.next() {
                if let answer { content.parents[answer.parent.id] = Saved(value: answer, date: now) }
                next()
            }
        }
        content.newestEvent = history.events.first?.id
        content.isFilled = true
    }

    /// Nothing is written after this returns.
    nonisolated func close() {
        isClosed.withLock { $0 = true }
    }

    // MARK: The file

    /// One that an older version of the app has written may not be readable. It is only a copy.
    private func read() -> Content {
        guard let data = try? Data(contentsOf: file) else { return Content() }
        return (try? JSONDecoder().decode(Content.self, from: data)) ?? Content()
    }

    private func write() {
        guard let data = try? JSONEncoder().encode(content) else { return }
        isClosed.withLock { isClosed in
            guard !isClosed else { return }
            // If it fails, the copy is only older than it could be.
            try? data.write(to: file, options: .atomic)
        }
    }
}

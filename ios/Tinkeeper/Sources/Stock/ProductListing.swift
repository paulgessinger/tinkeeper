import Foundation

/// What the list of all products shows.
nonisolated enum ProductListing {
    enum Filter: Hashable { case all, unused }

    /// A parent product and those of its products that were found.
    struct Entry: Identifiable, Equatable {
        let parent: ParentSummary
        let products: [Product]
        /// It was found itself, and not only some of its products.
        let isFound: Bool

        var id: UUID { parent.id }
    }

    static func isUnused(_ parent: ParentSummary) -> Bool { parent.count == 0 && parent.minimum == nil }

    /// What is chosen stays, also if it is not unused any more: it could not be deleted because of that.
    static func entries(
        in list: ProductList, filter: Filter, query: String, chosen: ProductSelection = ProductSelection()
    ) -> [Entry] {
        list.parents.compactMap { item in
            guard filter == .all || isUnused(item.parent) || item.rows.contains(where: chosen.contains) else { return nil }
            if query.isEmpty || item.parent.name.localizedStandardContains(query) {
                return Entry(parent: item.parent, products: item.products, isFound: true)
            }
            let products = item.products.filter { StockText.title(of: $0).localizedStandardContains(query) }
            return products.isEmpty ? nil : Entry(parent: item.parent, products: products, isFound: false)
        }
    }
}

nonisolated extension ProductList {
    /// What was deleted goes at once, also if the list cannot be loaded again.
    func without(parents: Set<UUID>, products: Set<UUID>) -> ProductList {
        guard !parents.isEmpty || !products.isEmpty else { return self }
        return ProductList(parents: self.parents.filter { !parents.contains($0.id) }.map { item in
            var item = item
            item.products.removeAll { products.contains($0.id) }
            item.parent.productCount = item.products.count
            return item
        })
    }
}

/// What is chosen in the list of all products. A chosen parent product includes all its products, as they are
/// deleted with it, also those that are not shown.
nonisolated struct ProductSelection: Equatable {
    enum Row: Hashable { case parent(UUID), product(UUID, of: UUID) }

    private(set) var chosen: Set<Row> = []

    var isEmpty: Bool { chosen.isEmpty }

    func contains(_ row: Row) -> Bool {
        if case let .product(_, parent) = row, chosen.contains(.parent(parent)) { return true }
        return chosen.contains(row)
    }

    /// The rows with a tick.
    func rows(in list: ProductList) -> Set<Row> { Set(list.parents.flatMap(\.rows).filter(contains)) }

    /// The list has changed which rows have a tick.
    mutating func change(to rows: Set<Row>, in list: ProductList) {
        let old = self.rows(in: list)
        for row in Self.parentsFirst(old.subtracting(rows)) where contains(row) { remove(row, in: list) }
        for row in Self.parentsFirst(rows.subtracting(old)) where !contains(row) { insert(row) }
    }

    /// Without what is at home. Of a parent product that was not found itself only the products, as others
    /// would go with it.
    static func deletable(in entries: [ProductListing.Entry]) -> [Row] {
        entries.flatMap { entry -> [Row] in
            if entry.isFound, entry.parent.count == 0 { return [.parent(entry.id)] }
            return entry.products.filter { $0.count == 0 }.map { .product($0.id, of: entry.id) }
        }
    }

    mutating func chooseAll(of entries: [ProductListing.Entry]) {
        for row in Self.deletable(in: entries) where !contains(row) { insert(row) }
    }

    func hasAll(of entries: [ProductListing.Entry]) -> Bool {
        let rows = Self.deletable(in: entries)
        return !rows.isEmpty && rows.allSatisfy(contains)
    }

    /// In the order of the list.
    func items(in list: ProductList) -> [Deletable] {
        list.parents.flatMap { item in
            if chosen.contains(.parent(item.id)) { return [Deletable(item.parent)] }
            return item.products.filter { chosen.contains(.product($0.id, of: item.id)) }.map { Deletable($0) }
        }
    }

    /// Somebody else may have deleted or moved some of it.
    mutating func keep(_ list: ProductList) {
        chosen.formIntersection(list.parents.flatMap(\.rows))
    }

    /// Another search or filter: what is not shown should not be deleted by accident.
    mutating func keep(_ entries: [ProductListing.Entry]) {
        chosen = Set(entries.flatMap { entry -> [Row] in
            if entry.isFound, chosen.contains(.parent(entry.id)) { return [.parent(entry.id)] }
            return entry.products.map { .product($0.id, of: entry.id) }.filter(contains)
        })
    }

    private mutating func insert(_ row: Row) {
        if case let .parent(id) = row {
            chosen = chosen.filter { if case .product(_, of: id) = $0 { false } else { true } }
        }
        chosen.insert(row)
    }

    /// Without one of its products, a parent product stays, but its other products are still chosen.
    private mutating func remove(_ row: Row, in list: ProductList) {
        if case let .product(_, parent) = row, chosen.remove(.parent(parent)) != nil {
            chosen.formUnion(list.parents.first { $0.id == parent }?.rows.dropFirst() ?? [])
        }
        chosen.remove(row)
    }

    private static func parentsFirst(_ rows: Set<Row>) -> [Row] {
        func isParent(_ row: Row) -> Bool { if case .parent = row { true } else { false } }
        return rows.filter(isParent) + rows.filter { !isParent($0) }
    }
}

private nonisolated extension ParentProducts {
    /// The parent product is the first.
    var rows: [ProductSelection.Row] { [.parent(id)] + products.map { .product($0.id, of: id) } }
}

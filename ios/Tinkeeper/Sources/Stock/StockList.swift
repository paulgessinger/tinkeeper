import Foundation

/// Which parent products Home shows, and in what order.
nonisolated enum StockList {
    enum Filter: Hashable {
        case all, low
        case location(UUID)
    }

    enum Order: String, CaseIterable {
        case name, expiry

        var title: LocalizedStringResource {
            switch self {
            case .name: .stockOrderName
            case .expiry: .stockOrderExpiry
            }
        }
    }

    /// Parents with neither stock nor a minimum are only found by searching.
    static func parents(in stock: Stock, filter: Filter, order: Order) -> [ParentSummary] {
        let shown = stock.parents.filter { parent in
            switch filter {
            case .all: parent.count > 0 || parent.minimum != nil
            case .low: parent.isLow
            case let .location(id): locations(of: parent).contains(id)
            }
        }
        return sorted(shown, by: order)
    }

    /// By name, what is running low comes first, as in the mockups. By date, no date comes last.
    static func sorted(_ parents: [ParentSummary], by order: Order) -> [ParentSummary] {
        parents.sorted { a, b in
            switch order {
            case .name:
                if a.isLow != b.isLow { return a.isLow }
            case .expiry:
                switch (a.nextExpiry, b.nextExpiry) {
                case let (x?, y?) where x != y: return x < y
                case (_?, nil): return true
                case (nil, _?): return false
                default: break
                }
            }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// The one with exactly this name. Names are unique, ignoring case.
    static func find(_ name: String, in parents: [ParentSummary]) -> ParentSummary? {
        func key(_ name: String) -> String { name.trimmed.folding(options: .caseInsensitive, locale: nil) }
        return parents.first { key($0.name) == key(name) }
    }

    static func lowCount(in stock: Stock) -> Int { stock.parents.count(where: \.isLow) }

    /// Locations in use, in the server's order.
    static func locations(in stock: Stock) -> [Location] {
        let used = Set(stock.parents.filter { $0.count > 0 || $0.minimum != nil }.flatMap(locations(of:)))
        return stock.locations.filter { used.contains($0.id) }
    }

    /// Falls back to all when a refresh has taken away the reason for the filter.
    static func valid(_ filter: Filter, in stock: Stock) -> Filter {
        switch filter {
        case .all: .all
        case .low: lowCount(in: stock) > 0 ? .low : .all
        case let .location(id): locations(in: stock).contains { $0.id == id } ? filter : .all
        }
    }

    /// Something that has run out is looked for where it belongs.
    static func locations(of parent: ParentSummary) -> [UUID] {
        parent.locationIds.isEmpty ? [parent.defaultLocationId] : parent.locationIds
    }
}

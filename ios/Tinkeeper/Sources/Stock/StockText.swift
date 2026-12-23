import Foundation

/// How stock is put into words, on screen and for VoiceOver.
nonisolated enum StockText {
    static func size(_ size: Size) -> String {
        let isLarge = size.value >= 1000
        let unit = switch size.unit {
        case .gram: isLarge ? "kg" : "g"
        case .millilitre: isLarge ? "l" : "ml"
        }
        let value = isLarge ? size.value / 1000 : size.value
        return "\(value.formatted(.number.precision(.fractionLength(0...2)))) \(unit)"
    }

    /// "4" for items, "2.5 kg" for an amount.
    static func minimum(_ minimum: Minimum) -> String {
        switch minimum.unit {
        case .items: minimum.value.formatted(.number.precision(.fractionLength(0)).grouping(.never))
        case .gram: size(Size(value: minimum.value, unit: .gram))
        case .millilitre: size(Size(value: minimum.value, unit: .millilitre))
        }
    }

    /// "Mutti Peeled tomatoes"
    static func name(of product: Product) -> String {
        guard let brand = product.info.brand, !brand.isEmpty,
              product.displayName.range(of: brand, options: [.anchored, .caseInsensitive]) == nil
        else { return product.displayName }
        return "\(brand) \(product.displayName)"
    }

    static func names(of ids: [UUID], in locations: [Location]) -> [String] {
        ids.compactMap { id in locations.first { $0.id == id }?.name }
    }

    /// "2 products". Nil for one, which is the usual case and looks like the parent product itself.
    static func productCount(of parent: ParentSummary) -> String? {
        parent.productCount > 1 ? "\(parent.productCount) products" : nil
    }

    /// "7 at home, 2 products"
    static func atHome(_ parent: ParentSummary) -> String {
        ["\(parent.count) at home", productCount(of: parent)].compactMap(\.self).joined(separator: ", ")
    }

    /// "Canned tomatoes, 7, Pantry and Cellar, 2 products"
    static func label(for parent: ParentSummary, locations: [Location]) -> String {
        var parts = [parent.name, parent.count == 0 ? "none" : "\(parent.count)"]
        let places = names(of: parent.locationIds, in: locations)
        if !places.isEmpty { parts.append(places.formatted(.list(type: .and))) }
        if let products = productCount(of: parent) { parts.append(products) }
        if parent.isLow, let minimum = parent.minimum { parts.append("low, keep \(Self.minimum(minimum))") }
        return parts.joined(separator: ", ")
    }

    static func label(for lot: ExpiringLot, today: LocalDate = LocalDate(.now)) -> String {
        let date = lot.expiresOn.date.formatted(.dateTime.weekday(.wide).day().month(.wide))
        let state = lot.expiresOn < today ? "expired on" : "use by"
        return "\(lot.parent.name), \(lot.count), \(state) \(date)"
    }

    /// Why a minimum by weight or volume may look lower than it should.
    static func uncounted(in parent: ParentSummary) -> String? {
        guard let minimum = parent.minimum, parent.uncounted > 0 else { return nil }
        let items = parent.uncounted == 1 ? "1 item does" : "\(parent.uncounted) items do"
        let kind = minimum.unit == .gram ? "weight" : "volume"
        return "\(items) not count towards the minimum, because the \(kind) is not known. Tap a product to add its size."
    }

    /// Everything at home together, if the size of each item is known and they are of one kind.
    static func totalSize(of products: [Product]) -> Size? {
        let stock = products.filter { $0.count > 0 }
        let sizes = stock.compactMap(\.info.size)
        guard let unit = sizes.first?.unit, sizes.count == stock.count, sizes.allSatisfy({ $0.unit == unit })
        else { return nil }
        return Size(value: stock.reduce(0) { $0 + Double($1.count) * ($1.info.size?.value ?? 0) }, unit: unit)
    }

    /// "Used 1 Cirio Chopped tomatoes"
    static func sentence(for event: StockEvent) -> String {
        let count = abs(event.delta)
        let name = event.productName
        return switch event.type {
        case .add: "Put in \(count) \(name)"
        case .use: "Used \(count) \(name)"
        case .discard: "Discarded \(count) \(name)"
        case .move: event.moved.map { "Moved \($0.count) \(name) to \($0.location)" } ?? "Moved \(name)"
        case .setExpiry: event.dated.map { sentence(for: $0, name: name) } ?? "Changed the date of \(name)"
        case .correct: "Corrected \(name) by \(signed(event.delta))"
        case .undo where event.delta == 0:
            event.moved.map { "Moved \($0.count) \(name) back to \($0.location)" }
                ?? event.dated.map { sentence(for: $0, name: name, isUndo: true) } ?? "Undid a change to \(name)"
        case .undo: "Undid a change: \(signed(event.delta)) \(name)"
        }
    }

    private static func sentence(for dated: StockEvent.Dated, name: String, isUndo: Bool = false) -> String {
        guard let date = dated.expiresOn else {
            return "Removed the date of \(dated.count) \(name)" + (isUndo ? " again" : "")
        }
        return "Set the date of \(dated.count) \(name) \(isUndo ? "back to" : "to") \(ScanText.date(date))"
    }

    /// "Parent product of 2 products"
    static func parentLabel(of products: [Product]) -> String {
        switch products.count {
        case 0: "Parent product"
        case 1: "Parent product of “\(name(of: products[0]))”"
        default: "Parent product of \(products.count) products"
        }
    }

    private static func signed(_ delta: Int) -> String {
        delta < 0 ? "−\(-delta)" : "+\(delta)"
    }
}

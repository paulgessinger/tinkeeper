import Foundation

/// How stock is put into words, on screen and for VoiceOver.
nonisolated enum StockText {
    /// "14:30", with the day unless it is today.
    static func moment(_ date: Date, calendar: Calendar = .current) -> String {
        calendar.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }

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
        parent.productCount > 1 ? String(localized: .parentProductCount(count: parent.productCount)) : nil
    }

    /// "7 at home, 2 products"
    static func atHome(_ parent: ParentSummary) -> String {
        [String(localized: .countAtHome(count: parent.count)), productCount(of: parent)].compactMap(\.self).joined(separator: ", ")
    }

    /// "Canned tomatoes, 7, Pantry and Cellar, 2 products"
    static func label(for parent: ParentSummary, locations: [Location]) -> String {
        var parts = [parent.name, parent.count == 0 ? String(localized: .stockLabelNone) : "\(parent.count)"]
        let places = names(of: parent.locationIds, in: locations)
        if !places.isEmpty { parts.append(places.formatted(.list(type: .and))) }
        if let products = productCount(of: parent) { parts.append(products) }
        if parent.isLow, let minimum = parent.minimum {
            parts.append(String(localized: .stockLabelLow(minimum: Self.minimum(minimum))))
        }
        return parts.joined(separator: ", ")
    }

    static func label(for lot: ExpiringLot, today: LocalDate = LocalDate(.now)) -> String {
        let date = lot.expiresOn.date.formatted(.dateTime.weekday(.wide).day().month(.wide))
        return String(localized: lot.expiresOn < today
            ? .stockExpiredOn(parent: lot.parent.name, count: lot.count, date: date)
            : .stockUseBy(parent: lot.parent.name, count: lot.count, date: date))
    }

    /// Why a minimum by weight or volume may look lower than it should.
    static func uncounted(in parent: ParentSummary) -> String? {
        guard let minimum = parent.minimum, parent.uncounted > 0 else { return nil }
        return String(localized: minimum.unit == .gram
            ? .stockUncountedWeight(count: parent.uncounted) : .stockUncountedVolume(count: parent.uncounted))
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
    static func sentence(for event: StockEvent) -> String { String(localized: text(for: event)) }

    static func text(for event: StockEvent) -> LocalizedStringResource {
        let count = abs(event.delta)
        let name = event.productName
        return switch event.type {
        case .add: .eventAdded(count: count, product: name)
        case .use: .eventUsed(count: count, product: name)
        case .discard: .eventDiscarded(count: count, product: name)
        case .move:
            event.moved.map { .eventMoved(count: $0.count, product: name, location: $0.location) }
                ?? .eventMovedUnknown(product: name)
        case .setExpiry: event.dated.map { text(for: $0, name: name) } ?? .eventDatedUnknown(product: name)
        case .correct: .eventCorrected(product: name, change: signed(event.delta))
        case .undo where event.delta == 0:
            event.moved.map { .eventMovedBack(count: $0.count, product: name, location: $0.location) }
                ?? event.dated.map { text(for: $0, name: name, isUndo: true) } ?? .eventUndoneUnknown(product: name)
        case .undo: .eventUndone(change: signed(event.delta), product: name)
        }
    }

    private static func text(
        for dated: StockEvent.Dated, name: String, isUndo: Bool = false
    ) -> LocalizedStringResource {
        guard let date = dated.expiresOn.map(ScanText.date) else {
            return isUndo
                ? .eventUndatedAgain(count: dated.count, product: name) : .eventUndated(count: dated.count, product: name)
        }
        return isUndo
            ? .eventDatedBack(count: dated.count, product: name, date: date)
            : .eventDated(count: dated.count, product: name, date: date)
    }

    /// "Parent product of 2 products"
    static func parentLabel(of products: [Product]) -> LocalizedStringResource {
        switch products.count {
        case 0: .parentProduct
        case 1: .parentOfProduct(product: name(of: products[0]))
        default: .parentOfProducts(count: products.count)
        }
    }

    private static func signed(_ delta: Int) -> String {
        delta < 0 ? "−\(-delta)" : "+\(delta)"
    }
}

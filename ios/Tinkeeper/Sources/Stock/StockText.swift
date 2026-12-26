import Foundation

/// How stock is put into words, on screen and for VoiceOver.
nonisolated enum StockText {
    /// "14:30", with the day unless it is today.
    static func moment(_ date: Date, calendar: Calendar = .current) -> String {
        calendar.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }

    /// "400 g", "1.234 kg" or "6 pieces"
    static func size(_ size: Size) -> String {
        // Far more than anyone has at home, but a number that is too large would crash.
        if size.unit == .pieces { return String(localized: .sizePieces(count: Int(min(size.value, 1e15)))) }
        let unit = SizeUnit(for: size.value, in: size.unit)
        return "\((size.value / unit.factor).formatted(.number.precision(.fractionLength(0...3)))) \(unit.title)"
    }

    /// What one item weighs. "500 g each" if it is said about several.
    static func weight(_ grams: Int, count: Int = 1) -> String {
        let weight = size(Size(value: Double(grams), unit: .gram))
        return count > 1 ? String(localized: .weightEach(weight: weight)) : weight
    }

    static func part(_ part: Part) -> String { size(Size(part)) }

    /// "4 of 6 pieces left", or "280 g of 480 g left". Nil if nothing was taken out of it.
    static func left(of lot: Lot, in product: Product) -> String? {
        guard let left = lot.left else { return nil }
        guard let full = lot.full(in: product), full.unit == left.unit, full.value > left.value else { return Self.left(left) }
        return String(localized: .lotLeft(left: left.unit == .pieces ? "\(left.value)" : part(left), full: part(full)))
    }

    /// "4 pieces left"
    static func left(_ left: Part) -> String { String(localized: .lotLeftOnly(left: part(left))) }

    /// What tells it apart from other items of the product, besides place and date: what is left in it, or its weight.
    static func content(of lot: Lot, in product: Product) -> String? { left(of: lot, in: product) ?? weight(of: lot, in: product) }

    /// Nil if none was given, unless that is what tells it apart from other items of the product.
    static func weight(of lot: Lot, in product: Product) -> String? {
        if let weight = lot.weight { return Self.weight(weight, count: lot.count) }
        guard product.info.size == nil, product.lots.contains(where: { $0.weight != nil }) else { return nil }
        return String(localized: .lotNotWeighed)
    }

    /// "4" for items, "2.5 kg" for an amount.
    static func minimum(_ minimum: Minimum) -> String {
        guard let unit = minimum.sizeUnit else {
            return minimum.value.formatted(.number.precision(.fractionLength(0)).grouping(.never))
        }
        return size(Size(value: minimum.value, unit: unit))
    }

    /// "Mutti Peeled tomatoes"
    static func name(of product: Product) -> String {
        guard let brand = product.info.brand, !brand.isEmpty,
              product.displayName.range(of: brand, options: [.anchored, .caseInsensitive]) == nil
        else { return product.displayName }
        return "\(brand) \(product.displayName)"
    }

    /// "Mutti Peeled tomatoes, 400 g", where products that only differ in size have to be told apart.
    static func title(of product: Product) -> String {
        [name(of: product), product.info.size.map(size)].compactMap(\.self).joined(separator: ", ")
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

    /// "7 at home, 2 products, keep 4", or "None at home"
    static func summary(of parent: ParentSummary) -> String {
        [
            parent.count == 0 ? String(localized: .parentNoneAtHome) : String(localized: .countAtHome(count: parent.count)),
            productCount(of: parent), parent.minimum.map { String(localized: .stockKeep(minimum: minimum($0))) },
        ].compactMap(\.self).joined(separator: ", ")
    }

    /// "Canned tomatoes, 7, Pantry and Cellar, 2 products", or "Cherries, 4, Pantry, 1.88 kg"
    static func label(for parent: ParentSummary, locations: [Location]) -> String {
        var parts = [parent.name, parent.count == 0 ? String(localized: .stockLabelNone) : "\(parent.count)"]
        let places = names(of: parent.locationIds, in: locations)
        if !places.isEmpty { parts.append(places.formatted(.list(type: .and))) }
        if let products = productCount(of: parent) { parts.append(products) }
        if let total = Self.total(of: parent) { parts.append(total) }
        if let opened = opened(of: parent) { parts.append(opened) }
        if parent.isLow, let minimum = parent.minimum {
            parts.append(String(localized: .stockLabelLow(minimum: Self.minimum(minimum))))
        }
        return parts.joined(separator: ", ")
    }

    static func label(for lot: ExpiringLot, today: LocalDate = LocalDate(.now)) -> String {
        let date = lot.expiresOn.date.formatted(.dateTime.weekday(.wide).day().month(.wide))
        let text = String(localized: lot.expiresOn < today
            ? .stockExpiredOn(parent: lot.parent.name, count: lot.count, date: date)
            : .stockUseBy(parent: lot.parent.name, count: lot.count, date: date))
        return [text, content(of: lot)].compactMap(\.self).joined(separator: ", ")
    }

    /// What is left in it, or what it weighs.
    static func content(of lot: ExpiringLot) -> String? {
        lot.left.map { left($0) } ?? lot.weight.map { weight($0, count: lot.count) }
    }

    /// Why a minimum that is an amount may look lower than it should.
    static func uncounted(in parent: ParentSummary) -> String? {
        guard let unit = parent.minimum?.sizeUnit, parent.uncounted > 0 else { return nil }
        let count = parent.uncounted
        let text: LocalizedStringResource = switch unit {
        case .gram: parent.asksForWeight ? .stockUncountedUnweighed(count: count) : .stockUncountedWeight(count: count)
        case .millilitre: .stockUncountedVolume(count: count)
        case .pieces: .stockUncountedPieces(count: count)
        }
        return String(localized: text)
    }

    /// Before something is put in that will not count towards the minimum.
    static func notCounted(_ minimum: Minimum, asksForWeight: Bool) -> LocalizedStringResource {
        let amount = Self.minimum(minimum)
        return switch minimum.unit {
        case .gram where asksForWeight: .addNotCountedWeight(minimum: amount)
        case .pieces: .addNotCountedPieces(minimum: amount)
        default: .addNotCounted(minimum: amount)
        }
    }

    /// The same in the form for a new product, which has a field for its size.
    static func sizeWanted(_ minimum: Minimum, asksForWeight: Bool) -> LocalizedStringResource {
        let amount = Self.minimum(minimum)
        return switch minimum.unit {
        case .gram where asksForWeight: .sortSizeWantedWeighed(minimum: amount)
        case .gram, .items: .sortSizeWantedWeight(minimum: amount)
        case .millilitre: .sortSizeWantedVolume(minimum: amount)
        case .pieces: .sortSizeWantedPieces(minimum: amount)
        }
    }

    /// Only shown on Home where the number of items alone says too little.
    static func total(of parent: ParentSummary) -> String? {
        guard let total = parent.total else { return nil }
        let asks = parent.asksForWeight || parent.asksForAmount
        return asks || parent.started > 0 || total.unit == .pieces ? size(total) : nil
    }

    /// "1 opened". Nil if nothing was taken out of any of them.
    static func opened(of parent: ParentSummary) -> String? {
        parent.started > 0 ? String(localized: .parentOpened(count: parent.started)) : nil
    }

    /// "Used 1 Cirio Chopped tomatoes", "Put in 2 Cherries, 500 g each" or "Used 2 pieces of Eggs, 4 pieces left"
    static func sentence(for event: StockEvent) -> String {
        if let amount = event.amount {
            let left = event.left.map { Self.left($0) } ?? (event.type == .undo ? String(localized: .eventFullAgain) : nil)
            return [String(localized: text(for: amount, of: event)), left].compactMap(\.self).joined(separator: ", ")
        }
        if let left = event.left {
            return [String(localized: text(for: event)), String(localized: abs(event.delta) > 1
                ? .eventWithLeftEach(left: part(left)) : .eventWithLeft(left: part(left)))]
                .joined(separator: ", ")
        }
        return [String(localized: text(for: event)), event.weight.map { weight($0, count: abs(event.delta)) }]
            .compactMap(\.self).joined(separator: ", ")
    }

    private static func text(for amount: Part, of event: StockEvent) -> LocalizedStringResource {
        let amount = part(amount), name = event.productName
        return switch event.type {
        case .undo: .eventPutBackPart(amount: amount, product: name)
        case .discard where event.left == nil: .eventDiscardedRest(amount: amount, product: name)
        case .discard: .eventDiscardedPart(amount: amount, product: name)
        default: event.left == nil
            ? .eventUsedRest(amount: amount, product: name) : .eventUsedPart(amount: amount, product: name)
        }
    }

    private static func text(for event: StockEvent) -> LocalizedStringResource {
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
        case .setWeight: event.weighed.map { text(for: $0, name: name) } ?? .eventWeightUnknown(product: name)
        case .setLeft: event.measured.map { text(for: $0, name: name) } ?? .eventLeftUnknown(product: name)
        case .correct: .eventCorrected(product: name, change: signed(event.delta))
        case .undo where event.delta == 0:
            event.moved.map { .eventMovedBack(count: $0.count, product: name, location: $0.location) }
                ?? event.dated.map { text(for: $0, name: name, isUndo: true) }
                ?? event.weighed.map { text(for: $0, name: name, isUndo: true) }
                ?? event.measured.map { text(for: $0, name: name, isUndo: true) } ?? .eventUndoneUnknown(product: name)
        case .undo: .eventUndone(change: signed(event.delta), product: name)
        case .other: .eventOther(product: name)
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

    private static func text(
        for weighed: StockEvent.Weighed, name: String, isUndo: Bool = false
    ) -> LocalizedStringResource {
        guard let weight = weighed.weight.map({ Self.weight($0, count: weighed.count) }) else {
            return isUndo
                ? .eventUnweighedAgain(count: weighed.count, product: name)
                : .eventUnweighed(count: weighed.count, product: name)
        }
        return isUndo
            ? .eventWeighedBack(count: weighed.count, product: name, weight: weight)
            : .eventWeighed(count: weighed.count, product: name, weight: weight)
    }

    private static func text(
        for measured: StockEvent.Measured, name: String, isUndo: Bool = false
    ) -> LocalizedStringResource {
        guard let left = measured.left.map(part) else { return .eventLeftFull(count: measured.count, product: name) }
        return isUndo
            ? .eventLeftBack(count: measured.count, product: name, left: left)
            : .eventLeft(count: measured.count, product: name, left: left)
    }

    /// "Parent product of 2 products"
    static func parentLabel(of products: [Product]) -> LocalizedStringResource {
        switch products.count {
        case 0: .parentProduct
        case 1: .parentOfProduct(product: name(of: products[0]))
        default: .parentOfProducts(count: products.count)
        }
    }

    /// Without a server, nobody has a name.
    static func byline(_ name: String, _ detail: String) -> String {
        name.isEmpty ? detail : "\(name), \(detail)"
    }

    static func signed(_ delta: Int) -> String {
        delta < 0 ? "−\(-delta)" : "+\(delta)"
    }
}

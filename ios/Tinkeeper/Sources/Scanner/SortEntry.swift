import Foundation
import Observation

/// One unknown product being sorted out: what the form holds, and how far saving has come.
@Observable
final class SortEntry: Identifiable {
    enum State { case waiting, skipped, done, discarded }
    enum ParentChoice: Equatable { case existing(ParentSummary), new }

    enum SizeUnit: String, CaseIterable {
        case gram = "g", kilogram = "kg", millilitre = "ml", litre = "l"
        var factor: Double { self == .kilogram || self == .litre ? 1000 : 1 }
        var stored: Size.Unit { self == .gram || self == .kilogram ? .gram : .millilitre }
    }

    /// The product's own details as typed.
    struct Details: Equatable {
        var name = ""
        var brand = ""
        var size = ""
        var unit = SizeUnit.gram
        var shape: PackageShape?

        init(_ info: ProductInfo? = nil) {
            name = info?.name ?? ""
            brand = info?.brand ?? ""
            shape = info?.shape
            guard let known = info?.size else { return }
            let isLarge = known.value >= 1000
            unit = known.unit == .gram ? (isLarge ? .kilogram : .gram) : (isLarge ? .litre : .millilitre)
            size = (known.value / unit.factor).formatted(.number.precision(.fractionLength(0...3)).grouping(.never))
        }

        var parsedSize: Size? {
            let text = size.trimmed.replacing(",", with: ".")
            guard let value = Double(text), value > 0, value.isFinite else { return nil }
            return Size(value: value * unit.factor, unit: unit.stored)
        }

        var hasInvalidSize: Bool { !size.trimmed.isEmpty && parsedSize == nil }
    }

    struct NewParent: Equatable {
        var name = ""
        /// Nil means no minimum.
        var minimum: MinimumDraft?
        var asksForExpiry = false
        var defaultLocationId: UUID?
    }

    let id: String
    /// Nil for something added by hand, which has no inbox items either.
    let code: String?
    let items: [InboxItem]
    /// Scans that waited already before this session, which the count includes.
    var olderScans = 0

    var state = State.waiting
    /// The lookup was tried, and the form can be used.
    var isPrepared = false
    var isSaving = false
    var message: String?

    /// As looked up, to tell what the user changed.
    var info: ProductInfo?
    var details = Details()
    var parent: ParentChoice?
    var isSuggestion = false
    var newParent = NewParent()
    /// The chosen parent's products, any of which may get the barcode.
    var siblings: [Product] = []
    /// Nil creates a new product.
    var attachTo: Product?

    var scans: Int
    var itemsPerScan = 1
    var locationId: UUID?
    var hasChosenLocation = false
    /// For all items, once the user has chosen one. Until then each keeps the date it was scanned with.
    private(set) var expiresOn: LocalDate?
    private var hasChosenExpiry = false

    // How far it got. Requests are kept until answered, since they may have arrived.
    let newProductId = UUID()
    var parentRequest: ParentCreate?
    var productRequest: ProductCreate?
    /// Was created or got the barcode.
    var product: Product?
    var storedItemsPerScan: Int?
    var hasClearedFields = false
    var resolveRequests: [UUID: InboxResolve] = [:]
    var resolved: Set<UUID> = []
    var stockRequest: EventRequest?
    /// Where the last item went, for a correction of the count.
    var lotId: UUID?

    init(code: String, items: [InboxItem]) {
        id = code
        self.code = code
        self.items = items
        info = items.lazy.compactMap(\.info).first
        scans = items.reduce(0) { $0 + $1.scans }
        locationId = items.lazy.compactMap(\.locationId).first
        hasChosenLocation = locationId != nil
        expiresOn = Set(items.map(\.expiresOn)).count == 1 ? items[0].expiresOn : nil
        details = Details(info)
    }

    /// Something without a usable barcode.
    init(byHand scans: Int) {
        id = UUID().uuidString
        code = nil
        items = []
        self.scans = scans
        isPrepared = true
    }

    var hasSeveralDates: Bool { !hasChosenExpiry && Set(items.map(\.expiresOn)).count > 1 }
    /// Lowering the count would not say which date is meant.
    var minimumScans: Int { hasSeveralDates ? items.reduce(0) { $0 + $1.scans } : 1 }

    func chooseExpiry(_ date: LocalDate?) {
        expiresOn = date
        hasChosenExpiry = true
    }

    func expiry(of item: InboxItem) -> LocalDate? { hasChosenExpiry ? expiresOn : item.expiresOn }

    /// The product it belongs to, or will once it is saved.
    var finalProductId: UUID { attachTo?.id ?? product?.id ?? newProductId }

    var itemCount: Int { scans * (code == nil ? 1 : itemsPerScan) }
    var title: String {
        if let product { return ScanText.title(product.info, fallback: product.displayName) }
        return ScanText.title(info, fallback: code.map(ScanText.barcode) ?? "Without barcode")
    }

    // Parts of the form that can no longer be changed, because they are stored or may be.
    var isParentFixed: Bool { parentRequest != nil || isProductFixed }
    var isProductFixed: Bool { productRequest != nil || product != nil }
    var isStockFixed: Bool { !resolveRequests.isEmpty || !resolved.isEmpty || stockRequest != nil }
    var hasStarted: Bool { isParentFixed || isStockFixed }

    /// Only what differs from the lookup. Fields that were emptied are in ``clearedFields``.
    var edits: ProductInfo {
        let old = info ?? ProductInfo()
        var edits = ProductInfo()
        let name = details.name.trimmed, brand = details.brand.trimmed
        if !name.isEmpty, name != old.name { edits.name = name }
        if !brand.isEmpty, brand != old.brand { edits.brand = brand }
        if !hasSameSize(as: old) { edits.size = details.parsedSize }
        if details.shape != old.shape { edits.shape = details.shape }
        return edits
    }

    /// The lookup has them, and the user does not want them.
    var clearedFields: [ProductField] {
        var fields: [ProductField] = []
        if info?.name != nil, details.name.trimmed.isEmpty { fields.append(.name) }
        if info?.brand != nil, details.brand.trimmed.isEmpty { fields.append(.brand) }
        if info?.size != nil, details.size.trimmed.isEmpty { fields.append(.size) }
        if info?.shape != nil, details.shape == nil { fields.append(.shape) }
        return fields
    }

    /// An untouched size stays as it was looked up, whatever rounding its text had.
    private func hasSameSize(as old: ProductInfo) -> Bool {
        let shown = Details(old)
        return details.size.trimmed == shown.size && (details.unit == shown.unit || details.size.trimmed.isEmpty)
    }

    /// What is missing before it can be saved.
    var problem: String? {
        switch parent {
        case nil where product == nil: return "Choose a parent product."
        case .new:
            if newParent.name.trimmed.isEmpty { return "Give the parent product a name." }
            if newParent.defaultLocationId == nil { return "Choose where it is usually kept." }
        default: break
        }
        if product == nil, attachTo == nil, details.hasInvalidSize { return "The size has to be a number." }
        if parent == .new, let minimum = newParent.minimum, minimum.minimum == nil { return "The minimum has to be a number." }
        return locationId == nil ? "Choose a location." : nil
    }

    /// Set if a new product would not count towards the minimum of its parent.
    var uncountedMinimum: Minimum? {
        guard product == nil, attachTo == nil else { return nil }
        let minimum: Minimum? = switch parent {
        case let .existing(parent): parent.minimum
        case .new: newParent.minimum?.minimum
        case nil: nil
        }
        return minimum.flatMap { $0.counts(details.parsedSize) ? nil : $0 }
    }

    var parentName: String? {
        switch parent {
        case let .existing(parent): parent.name
        case .new: newParent.name.trimmed
        case nil: nil
        }
    }
}

nonisolated extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

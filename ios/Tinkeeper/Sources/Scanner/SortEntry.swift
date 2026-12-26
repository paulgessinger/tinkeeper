import Foundation
import Observation

/// One unknown product being sorted out: what the form holds, and how far saving has come.
@Observable
final class SortEntry: Identifiable {
    enum State { case waiting, skipped, done, discarded }
    enum ParentChoice: Equatable { case existing(ParentSummary), new }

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
    /// Open Food Facts was asked and does not have it.
    var isMissingUpstream = false
    /// Name, brand and size as read from the photo the user took for that.
    var onPhoto: ProductInfo?
    var isReadingPhoto = false
    /// Nothing was found on the last one.
    var isPhotoUnreadable = false
    var details = ProductDetails()
    var parent: ParentChoice?
    var isSuggestion = false
    /// It was known before the form was opened, and stays.
    var isParentGiven = false
    var newParent = ParentDraft()
    /// The chosen parent's products, any of which may get the barcode.
    var siblings: [Product] = []
    /// Nil creates a new product.
    var attachTo: Product?

    var scans: Int
    var itemsPerScan = 1
    var locationId: UUID?
    var hasChosenLocation = false
    /// Of one item. Kept while the field for it is hidden, see ``asksForWeight``.
    var weight = WeightDraft()
    /// What a shop's label says. The field for it is then shown even if the parent product does not ask.
    let readWeight: Int?
    /// For all items, once the user has chosen one. Until then each keeps the date it was scanned with.
    private(set) var expiresOn: LocalDate?
    private var hasChosenExpiry = false

    // How far it got. Requests are kept until answered, since they may have arrived.
    let newProductId = UUID()
    var parentRequest: ParentCreate?
    var productRequest: ProductCreate?
    /// Was created or got the barcode.
    var product: Product?
    /// Pre-create lookup of the chosen parent, kept across retries after a lost answer.
    var checkedParent: ParentSummary?
    /// Had one product before this one joined it, so the user may want to broaden its name.
    var parentToRename: ParentSummary?
    var storedItemsPerScan: Int?
    var hasClearedFields = false
    var resolveRequests: [UUID: InboxResolve] = [:]
    var resolved: Set<UUID> = []
    var stockRequest: EventRequest?
    /// Where the last item went, for a correction of the count.
    var lotId: UUID?
    /// Of what was added beyond the inbox, which is everything if there was no barcode.
    var event: StockEvent?

    init(code: String, items: [InboxItem]) {
        id = code
        self.code = code
        self.items = items
        readWeight = nil
        info = items.lazy.compactMap(\.info).first
        scans = items.reduce(0) { $0 + $1.scans }
        locationId = items.lazy.compactMap(\.locationId).first
        hasChosenLocation = locationId != nil
        expiresOn = Set(items.map(\.expiresOn)).count == 1 ? items[0].expiresOn : nil
        details = ProductDetails(info)
    }

    /// Something without a usable barcode.
    init(byHand scans: Int, expiresOn: LocalDate? = nil, readWeight: Int? = nil) {
        id = UUID().uuidString
        code = nil
        items = []
        self.scans = scans
        self.expiresOn = expiresOn
        self.readWeight = readWeight
        weight = WeightDraft(readWeight)
        // It is weighed every time.
        newParent.asksForWeight = readWeight != nil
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
        return ScanText.title(info, fallback: code.map(ScanText.barcode) ?? shownName ?? String(localized: .scanNewProduct))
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
        if !details.hasSameSize(as: old) { edits.size = details.parsedSize }
        if details.shape != old.shape { edits.shape = details.shape }
        if details.look != old.look { edits.look = details.look }
        return edits
    }

    /// With what is typed so far.
    var contribution: Contribution? {
        guard isMissingUpstream, attachTo == nil, let code else { return nil }
        return Contribution(code: code, info: details.info, fallback: parentName.flatMap { $0.isEmpty ? nil : $0 })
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

    /// Follows the parent product and the size, both of which may be chosen in the same form.
    var asksForWeight: Bool {
        let asks = switch parent {
        // Also the new one after it was stored, which was switched off if the user did not want it.
        case let .existing(parent): parent.asksForWeight || readWeight != nil && newParent.asksForWeight
        case .new: newParent.asksForWeight
        case nil: false
        }
        let hasSize = attachTo.map { $0.info.size != nil } ?? !details.size.trimmed.isEmpty
        return asks && !hasSize
    }

    /// Such as eggs, which nobody takes out by the box. A new parent product then asks how much.
    var comesInPieces: Bool { details.parsedSize?.unit == .pieces }

    /// For each of the items, in grams.
    var itemWeight: Int? { asksForWeight ? weight.grams : nil }

    /// What is missing before it can be saved.
    var problem: LocalizedStringResource? {
        switch parent {
        case nil where product == nil: return .sortProblemParent
        case .new:
            if newParent.name.trimmed.isEmpty { return .sortProblemName }
            if newParent.defaultLocationId == nil { return .sortProblemUsualLocation }
        default: break
        }
        if product == nil, attachTo == nil, details.hasInvalidSize {
            return details.unit == .pieces ? .sortProblemPieces : .sortProblemSize
        }
        if parent == .new, let minimum = newParent.minimum, minimum.minimum == nil { return .sortProblemMinimum }
        if locationId == nil { return .sortProblemLocation }
        return asksForWeight && weight.isInvalid ? .weightInvalid : nil
    }

    /// Set if a new product would not count towards the minimum of its parent.
    var uncountedMinimum: Minimum? {
        guard product == nil, attachTo == nil else { return nil }
        let minimum: Minimum? = switch parent {
        case let .existing(parent): parent.minimum
        case .new: newParent.minimum?.minimum
        case nil: nil
        }
        return minimum.flatMap { $0.counts(details.parsedSize, weight: itemWeight) ? nil : $0 }
    }

    /// Without a name of its own it has that of its parent product. That goes without saying where there is no barcode.
    var shownName: String? {
        [details.name.trimmed, code == nil ? parentName ?? "" : ""].first { !$0.isEmpty }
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

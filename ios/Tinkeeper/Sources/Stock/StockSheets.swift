import SwiftUI

/// Puts more of a product on the shelf. A page of ``AddSheet``.
struct AddStockPage: View {
    let detail: ParentDetail
    let locations: [Location]
    let isPushed: Bool
    /// For another product, by scanning it. Nil where that makes no sense.
    let onScan: (() -> Void)?
    /// For another product, without a barcode.
    let onNewProduct: () -> Void
    let onSaved: (AddedItems) -> Void
    let close: () -> Void
    private let hasReadDate: Bool
    /// From a shop's label.
    private let readWeight: Int?
    /// The line of a receipt that this puts in.
    private let receipt: ReceiptMark?

    @State private var id = UUID()
    @State private var productId: UUID?
    @State private var count: Int
    @State private var locationId: UUID
    @State private var hasDate: Bool
    @State private var date: LocalDate?
    @State private var weight: WeightDraft
    /// Something of it is gone already.
    @State private var isOpened = false
    @State private var left: PartDraft?
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    init(
        detail: ParentDetail, locations: [Location], count: Int = 1, expiresOn: LocalDate? = nil, readWeight: Int? = nil,
        receipt: ReceiptMark? = nil, isPushed: Bool = false, onScan: (() -> Void)?, onNewProduct: @escaping () -> Void, onSaved: @escaping (AddedItems) -> Void,
        close: @escaping () -> Void
    ) {
        self.detail = detail
        self.locations = locations
        self.isPushed = isPushed
        self.onScan = onScan
        self.onNewProduct = onNewProduct
        self.onSaved = onSaved
        self.close = close
        hasReadDate = expiresOn != nil
        self.readWeight = readWeight
        self.receipt = receipt
        _weight = State(initialValue: WeightDraft(readWeight))
        _productId = State(initialValue: detail.products.count == 1 ? detail.products[0].id : nil)
        _count = State(initialValue: count)
        _locationId = State(initialValue: detail.parent.defaultLocationId)
        _hasDate = State(initialValue: detail.parent.asksForExpiry || expiresOn != nil)
        _date = State(initialValue: expiresOn)
    }

    private var product: Product? { detail.products.first { $0.id == productId } }

    /// Like the date, a weight that was read is shown even if the parent product does not ask for it.
    private var asksForWeight: Bool {
        guard let product, product.info.size == nil else { return false }
        return detail.parent.asksForWeight || readWeight != nil
    }

    /// What one of them holds when it is full. Nil if nobody knows, or if nothing can be taken out of it.
    private var full: Part? {
        let weighed = asksForWeight ? weight.grams.map { Part(value: $0, unit: .gram) } : nil
        return (weighed ?? product?.info.size?.part).flatMap { $0.value > 1 ? $0 : nil }
    }

    private var request: EventRequest? {
        let isOpened = isOpened && full != nil
        guard let productId, !hasDate || date != nil, !asksForWeight || !weight.isInvalid,
              !isOpened || left?.part != nil else { return nil }
        return .add(
            id: id, productId: productId, locationId: locationId, expiresOn: hasDate ? date : nil,
            weight: asksForWeight ? weight.grams : nil, left: isOpened && left?.isAll == false ? left?.part : nil,
            count: count, receipt: receipt)
    }

    /// The minimum, if what is put in would not count towards it.
    private var missedMinimum: Minimum? {
        guard let product, let minimum = detail.parent.minimum else { return nil }
        return minimum.counts(product.info.size, weight: asksForWeight ? weight.grams : nil) ? nil : minimum
    }

    /// The day tapped last replaces the one before.
    private var days: Binding<Set<DateComponents>> {
        Binding {
            date.map { [Calendar.current.dateComponents([.calendar, .era, .year, .month, .day], from: $0.date)] } ?? []
        } set: { new in
            date = new.compactMap { Calendar.current.date(from: $0) }.map { LocalDate($0) }.first { $0 != date }
        }
    }

    var body: some View {
        ChangePage(
            title: .stockPutIn, saveTitle: .stockPutIn, request: request, isPushed: isPushed, onSaved: saved, close: close
        ) {
            Section {
                ForEach(detail.products) { product in
                    if detail.products.count > 1 {
                        Button { productId = product.id } label: { row(product) }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(productId == product.id ? .isSelected : [])
                    } else {
                        row(product)
                    }
                }
                NewProductMenu(onScan: onScan, onNewProduct: onNewProduct) {
                    Label(.addNewProduct, systemImage: "plus")
                        .foregroundStyle(Theme.tint)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                }
            } header: {
                if detail.products.count > 1 { Text(.product) }
            }
            .onChange(of: productId) {
                isOpened = false
                left?.text = ""
            }
            Section {
                CountField(title: .fieldCount, count: $count, range: 1...10_000)
                LocationPicker(title: .fieldLocation, locations: locations, selection: $locationId)
            } footer: {
                if !asksForWeight { notCounted }
            }
            if asksForWeight {
                Section {
                    WeightRow(weight: $weight)
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        WeightNote(weight: weight, count: count, read: readWeight)
                        if !weight.isInvalid { notCounted }
                    }
                }
            }
            if detail.parent.asksForExpiry || hasReadDate {
                Section {
                    Toggle(.fieldExpiryDate, isOn: $hasDate.animation(reducesMotion ? nil : .default))
                    if hasDate {
                        // DatePicker always has a day selected, which could be saved by mistake.
                        MultiDatePicker(.fieldExpiryDate, selection: days)
                    }
                } footer: {
                    if hasDate, date == nil {
                        Text(.addChooseDate)
                    }
                }
            }
            if let full {
                Section {
                    Toggle(.addOpened, isOn: $isOpened.animation(reducesMotion ? nil : .default))
                    if isOpened, let draft = Binding($left) {
                        PartRow(title: .leftStillInIt, draft: draft, startsTyping: true)
                    }
                } footer: {
                    if isOpened, let left, left.isInvalid {
                        PartProblem(draft: left)
                    } else if isOpened, count > 1 {
                        Text(.addOpenedAll(count: count))
                    }
                }
                .onChange(of: full, initial: true) {
                    // While the weight is typed, what is left stays.
                    if left?.most.unit == full.unit { left?.most = full } else { left = PartDraft(of: full) }
                }
            }
        }
    }

    @ViewBuilder private var notCounted: some View {
        if let missedMinimum { Text(StockText.notCounted(missedMinimum, asksForWeight: asksForWeight)) }
    }

    private func saved(_ request: EventRequest) {
        guard case let .add(_, productId, _, _, weight, _, count, _) = request,
              let product = detail.products.first(where: { $0.id == productId }) else { return }
        onSaved(AddedItems(product: product, count: count, weight: weight))
    }

    private func row(_ product: Product) -> some View {
        HStack(spacing: 12) {
            let art = PackageArt(shape: product.info.shape ?? .other, look: product.info.look, productId: product.id)
            PackageDrawing(art: art, scale: art.scale(filling: CGSize(width: 36, height: 36), limit: 1.4))
                .frame(width: 36)
            VStack(alignment: .leading) {
                Text(StockText.name(of: product)).foregroundStyle(Theme.ink)
                if let size = product.info.size {
                    Text(StockText.size(size)).font(.subheadline).foregroundStyle(Theme.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if detail.products.count > 1, productId == product.id {
                Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Theme.tint).accessibilityHidden(true)
            }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

/// Sets how many there really are. What is sent is the difference.
struct CorrectCountSheet: View {
    let lot: Lot
    let name: String

    @State private var id = UUID()
    @State private var count: Int

    init(lot: Lot, name: String) {
        self.lot = lot
        self.name = name
        _count = State(initialValue: lot.count)
    }

    var body: some View {
        ChangeSheet(
            title: .correctTitle, saveTitle: .commonSave,
            request: count == lot.count ? nil : .correct(id: id, lotId: lot.id, delta: count - lot.count)
        ) {
            Section {
                CountField(title: .correctThereAre, count: $count, range: 0...10_000)
            } header: {
                Text(name)
            } footer: {
                Text(.correctHint(count: lot.count))
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Puts items somewhere else. All of them, unless told otherwise.
struct MoveSheet: View {
    let lot: Lot
    let name: String
    let places: [Location]

    @State private var id = UUID()
    @State private var count: Int
    @State private var locationId: UUID?

    init(lot: Lot, name: String, locations: [Location]) {
        self.lot = lot
        self.name = name
        places = locations.filter { $0.id != lot.locationId }
        _count = State(initialValue: lot.count)
        _locationId = State(initialValue: places.count == 1 ? places[0].id : nil)
    }

    var body: some View {
        ChangeSheet(
            title: .moveTitle, saveTitle: .moveTitle,
            request: locationId.map { .move(id: id, lotId: lot.id, locationId: $0, count: count) }
        ) {
            if lot.count > 1 {
                Section(.moveCountHere(product: name, count: lot.count)) {
                    CountField(title: .fieldCount, count: $count, range: 1...lot.count)
                }
            }
            Section {
                ForEach(places) { place in
                    Button { locationId = place.id } label: {
                        HStack {
                            Text(place.name).foregroundStyle(Theme.ink)
                            Spacer()
                            if locationId == place.id {
                                Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Theme.tint)
                                    .accessibilityHidden(true)
                            }
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(locationId == place.id ? .isSelected : [])
                }
            } header: {
                Text(lot.count > 1 ? .moveTo : .moveProductTo(product: name))
            } footer: {
                if places.isEmpty { Text(.moveNoOther) }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Gives items another expiry date, or none. All of them, unless told otherwise.
struct LotExpirySheet: View {
    let lot: Lot
    let name: String

    @State private var id = UUID()
    @State private var count: Int
    @State private var hasDate = true
    @State private var date: LocalDate?
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    init(lot: Lot, name: String) {
        self.lot = lot
        self.name = name
        _count = State(initialValue: lot.count)
        _date = State(initialValue: lot.expiresOn)
    }

    private var request: EventRequest? {
        let new = hasDate ? date : nil
        guard new != lot.expiresOn, !hasDate || date != nil else { return nil }
        return .setExpiry(id: id, lotId: lot.id, expiresOn: new, count: count)
    }

    var body: some View {
        ChangeSheet(title: .fieldExpiryDate, saveTitle: .commonSave, request: request) {
            if lot.count > 1 {
                Section(.moveCountHere(product: name, count: lot.count)) {
                    CountField(title: .fieldCount, count: $count, range: 1...lot.count)
                }
            }
            Section {
                if lot.expiresOn != nil { Toggle(.fieldExpiryDate, isOn: $hasDate.animation(reducesMotion ? nil : .default)) }
                if hasDate { ExpiryEntry(date: $date).padding(.vertical, 4) }
            } header: {
                if lot.count == 1 { Text(name) }
            }
        }
    }
}

/// Says what one of the items weighs, or that this is not known. All of them, unless told otherwise.
struct LotWeightSheet: View {
    let lot: Lot
    let name: String

    @State private var id = UUID()
    @State private var count: Int
    @State private var hasWeight = true
    @State private var weight: WeightDraft
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    init(lot: Lot, name: String) {
        self.lot = lot
        self.name = name
        _count = State(initialValue: lot.count)
        _weight = State(initialValue: WeightDraft(lot.weight))
    }

    private var request: EventRequest? {
        let new = hasWeight ? weight.grams : nil
        guard new != lot.weight, !hasWeight || new != nil else { return nil }
        return .setWeight(id: id, lotId: lot.id, weight: new, count: count)
    }

    var body: some View {
        ChangeSheet(title: .fieldWeight, saveTitle: .commonSave, request: request) {
            if lot.count > 1 {
                Section(.moveCountHere(product: name, count: lot.count)) {
                    CountField(title: .fieldCount, count: $count, range: 1...lot.count)
                }
            }
            Section {
                if lot.weight != nil { Toggle(.fieldWeight, isOn: $hasWeight.animation(reducesMotion ? nil : .default)) }
                if hasWeight { WeightRow(weight: $weight, prompt: .fieldWeightAdd, startsTyping: lot.weight == nil) }
            } header: {
                if lot.count == 1 { Text(name) }
            } footer: {
                if hasWeight { WeightNote(weight: weight, count: count) }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Says what is still in one of the items, after a mistake or if nobody wrote down what was taken out.
struct LotLeftSheet: View {
    let lot: Lot
    let name: String
    /// What a full one holds, if that is known.
    private let full: Part?

    @State private var id = UUID()
    @State private var count = 1
    @State private var isOpened = true
    @State private var left: PartDraft
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    /// Nil if nobody knows what it holds.
    init?(lot: Lot, product: Product, name: String) {
        guard let held = lot.held(in: product) else { return nil }
        self.lot = lot
        self.name = name
        full = lot.full(in: product)
        // The size of the product may have been changed since, even to another unit.
        let isKnown = full.map { $0.unit == held.unit && $0.value >= held.value } ?? true
        _left = State(initialValue: PartDraft(of: full ?? held, value: isKnown ? held.value : nil))
    }

    private var request: EventRequest? {
        guard !isOpened || left.part != nil else { return nil }
        let new = isOpened && left.part != full ? left.part : nil
        return new == lot.left ? nil : .setLeft(id: id, lotId: lot.id, left: new, count: count)
    }

    var body: some View {
        ChangeSheet(title: .leftTitle, saveTitle: .commonSave, request: request) {
            if lot.count > 1 {
                Section(.moveCountHere(product: name, count: lot.count)) {
                    CountField(title: .fieldCount, count: $count, range: 1...lot.count)
                }
            }
            Section {
                if lot.left != nil { Toggle(.leftIsOpened, isOn: $isOpened.animation(reducesMotion ? nil : .default)) }
                if isOpened { PartRow(title: .leftStillInIt, draft: $left, startsTyping: true) }
            } header: {
                if lot.count == 1 { Text(name) }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if isOpened { PartProblem(draft: left) }
                    if let full { Text(.leftFullHolds(amount: StockText.part(full))) }
                    if isOpened { Text(.leftHint) }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

struct ParentEditor: View {
    let api: any TinkeeperAPI
    let id: UUID
    let locations: [Location]

    @Environment(AppModel.self) private var model
    @State private var draft: ParentDraft

    init(api: any TinkeeperAPI, parent: ParentSummary, locations: [Location]) {
        self.api = api
        self.locations = locations
        id = parent.id
        _draft = State(initialValue: ParentDraft(
            name: parent.name, minimum: parent.minimum.map { MinimumDraft($0) }, asksForExpiry: parent.asksForExpiry,
            asksForWeight: parent.asksForWeight, asksForAmount: parent.asksForAmount, defaultLocationId: parent.defaultLocationId))
    }

    private var canSave: Bool { !draft.name.trimmed.isEmpty && (draft.minimum == nil || draft.minimum?.minimum != nil) }

    var body: some View {
        FormSheet(title: .parentEdit, saveTitle: .commonSave, canSave: canSave, save: save) {
            Section {
                ParentFields(draft: $draft, locationId: $draft.defaultLocationId, locations: locations)
            } header: {
                ParentProductLabel().textCase(nil)
            } footer: {
                Text(footer)
            }
        }
    }

    private var footer: String {
        var sentences: [LocalizedStringResource] = [.parentFooterPlace]
        if let minimum = draft.minimum {
            if let unit = minimum.unit {
                sentences.insert(
                    unit.base == .gram && draft.asksForWeight ? .parentFooterSizeWeighed : .parentFooterSize, at: 0)
            }
            sentences.insert(.parentFooterMinimum, at: 0)
        }
        return sentences.map { String(localized: $0) }.joined(separator: " ")
    }

    private func save() async -> FormOutcome {
        guard let locationId = draft.defaultLocationId else { return .ignored }
        do {
            _ = try await api.updateParent(id, ParentUpdate(
                name: draft.name.trimmed, defaultLocationId: locationId, minimum: draft.minimum?.minimum,
                asksForExpiry: draft.asksForExpiry, asksForWeight: draft.asksForWeight,
                asksForAmount: draft.asksForAmount ?? false))
            model.stockChanged()
            return .saved
        } catch {
            return model.report(error).map(FormOutcome.failed) ?? .ignored
        }
    }
}

/// Offers a broader name when a second product joins a parent product.
struct RenameParentSheet: View {
    let api: any TinkeeperAPI
    let parent: ParentSummary
    var onRenamed: (ParentSummary) -> Void = { _ in }

    @Environment(AppModel.self) private var model
    @State private var name: String
    @FocusState private var isFocused: Bool

    init(api: any TinkeeperAPI, parent: ParentSummary, onRenamed: @escaping (ParentSummary) -> Void = { _ in }) {
        self.api = api
        self.parent = parent
        self.onRenamed = onRenamed
        _name = State(initialValue: parent.name)
    }

    var body: some View {
        FormSheet(
            title: .parentRename, saveTitle: .commonSave,
            canSave: !name.trimmed.isEmpty && name.trimmed != parent.name, save: save
        ) {
            Section {
                TextField(.parentName, text: $name, prompt: Text(.parentNameExample))
                    .focused($isFocused)
                    .accessibilityHint(.parentRenameSecondProduct(parent: parent.name))
            } footer: {
                Text(.parentRenameSecondProduct(parent: parent.name))
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear { isFocused = true }
    }

    private func save() async -> FormOutcome {
        do {
            let updated = try await api.updateParent(parent.id, ParentUpdate(
                name: name.trimmed, defaultLocationId: parent.defaultLocationId, minimum: parent.minimum,
                asksForExpiry: parent.asksForExpiry, asksForWeight: parent.asksForWeight, asksForAmount: parent.asksForAmount))
            model.stockChanged()
            onRenamed(updated)
            return .saved
        } catch {
            return model.report(error).map(FormOutcome.failed) ?? .ignored
        }
    }
}

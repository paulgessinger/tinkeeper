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
    let onSaved: (Product, Int) -> Void
    let close: () -> Void
    private let hasReadDate: Bool

    @State private var id = UUID()
    @State private var productId: UUID?
    @State private var count: Int
    @State private var locationId: UUID
    @State private var hasDate: Bool
    @State private var date: LocalDate?

    init(
        detail: ParentDetail, locations: [Location], count: Int = 1, expiresOn: LocalDate? = nil, isPushed: Bool = false,
        onScan: (() -> Void)?, onNewProduct: @escaping () -> Void, onSaved: @escaping (Product, Int) -> Void,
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
        _productId = State(initialValue: detail.products.count == 1 ? detail.products[0].id : nil)
        _count = State(initialValue: count)
        _locationId = State(initialValue: detail.parent.defaultLocationId)
        _hasDate = State(initialValue: detail.parent.asksForExpiry || expiresOn != nil)
        _date = State(initialValue: expiresOn)
    }

    private var request: EventRequest? {
        guard let productId, !hasDate || date != nil else { return nil }
        return .add(
            id: id, productId: productId, locationId: locationId, expiresOn: hasDate ? date : nil, count: count)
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
            Section {
                CountField(title: .fieldCount, count: $count, range: 1...10_000)
                LocationPicker(title: .fieldLocation, locations: locations, selection: $locationId)
            } footer: {
                if let product = detail.products.first(where: { $0.id == productId }), let minimum = detail.parent.minimum,
                   !minimum.counts(product.info.size) {
                    Text(.addNotCounted(minimum: StockText.minimum(minimum)))
                }
            }
            if detail.parent.asksForExpiry || hasReadDate {
                Section {
                    Toggle(.fieldExpiryDate, isOn: $hasDate.animation())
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
        }
    }

    private func saved(_ request: EventRequest) {
        guard case let .add(_, productId, _, _, count) = request,
              let product = detail.products.first(where: { $0.id == productId }) else { return }
        onSaved(product, count)
    }

    private func row(_ product: Product) -> some View {
        HStack(spacing: 12) {
            let art = PackageArt(shape: product.info.shape ?? .other, productId: product.id)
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
                Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Theme.tint)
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
                if lot.expiresOn != nil { Toggle(.fieldExpiryDate, isOn: $hasDate.animation()) }
                if hasDate { ExpiryEntry(date: $date).padding(.vertical, 4) }
            } header: {
                if lot.count == 1 { Text(name) }
            }
        }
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
            defaultLocationId: parent.defaultLocationId))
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
            if minimum.unit != nil { sentences.insert(.parentFooterSize, at: 0) }
            sentences.insert(.parentFooterMinimum, at: 0)
        }
        return sentences.map { String(localized: $0) }.joined(separator: " ")
    }

    private func save() async -> FormOutcome {
        guard let locationId = draft.defaultLocationId else { return .ignored }
        do {
            _ = try await api.updateParent(id, ParentUpdate(
                name: draft.name.trimmed, defaultLocationId: locationId, minimum: draft.minimum?.minimum,
                asksForExpiry: draft.asksForExpiry))
            model.stockChanged()
            return .saved
        } catch {
            return model.report(error).map(FormOutcome.failed) ?? .ignored
        }
    }
}

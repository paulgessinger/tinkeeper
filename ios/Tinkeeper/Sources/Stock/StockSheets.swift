import SwiftUI

/// Puts more of a product on the shelf.
struct AddStockSheet: View {
    let detail: ParentDetail
    let locations: [Location]

    @State private var id = UUID()
    @State private var productId: UUID?
    @State private var count = 1
    @State private var locationId: UUID
    @State private var hasDate: Bool
    @State private var date: DateComponents?

    init(detail: ParentDetail, locations: [Location], product: Product? = nil) {
        self.detail = detail
        self.locations = locations
        let only = detail.products.count == 1 ? detail.products[0] : nil
        _productId = State(initialValue: (product ?? only)?.id)
        _locationId = State(initialValue: detail.parent.defaultLocationId)
        _hasDate = State(initialValue: detail.parent.asksForExpiry)
    }

    private var request: EventRequest? {
        guard let productId, !hasDate || date != nil else { return nil }
        return .add(
            id: id, productId: productId, locationId: locationId,
            expiresOn: hasDate ? date.flatMap { Calendar.current.date(from: $0) }.map { LocalDate($0) } : nil,
            count: count)
    }

    /// The day tapped last replaces the one before.
    private var days: Binding<Set<DateComponents>> {
        Binding {
            date.map { [$0] } ?? []
        } set: { new in
            date = new.first { $0 != date }
        }
    }

    var body: some View {
        ChangeSheet(title: "Put in", saveTitle: "Put in", request: request) {
            if detail.products.count > 1 {
                Section("Product") {
                    ForEach(detail.products) { product in
                        Button { productId = product.id } label: { row(product) }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(productId == product.id ? .isSelected : [])
                    }
                }
            } else if let product = detail.products.first {
                Section { row(product) }
            }
            Section {
                CountField(title: "Count", count: $count, range: 1...10_000)
                LocationPicker(title: "Location", locations: locations, selection: $locationId)
            } footer: {
                if let product = detail.products.first(where: { $0.id == productId }), let minimum = detail.parent.minimum,
                   !minimum.counts(product.info.size) {
                    Text("It will not count towards the minimum of \(StockText.minimum(minimum)), because its size is not known. Add the size to the product first or later.")
                }
            }
            if detail.parent.asksForExpiry {
                Section {
                    Toggle("Expiry date", isOn: $hasDate.animation())
                    if hasDate {
                        // DatePicker always has a day selected, which could be saved by mistake.
                        MultiDatePicker("Expiry date", selection: days)
                    }
                } footer: {
                    if hasDate, date == nil {
                        Text("Choose the date on the package, or switch this off if there is none.")
                    }
                }
            }
        }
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
            title: "Correct count", saveTitle: "Save",
            request: count == lot.count ? nil : .correct(id: id, lotId: lot.id, delta: count - lot.count)
        ) {
            Section {
                CountField(title: "There are", count: $count, range: 0...10_000)
            } header: {
                Text(name)
            } footer: {
                Text("Tinkeeper has \(lot.count). Correct the count if that is wrong, not when you use something.")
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
            title: "Move", saveTitle: "Move",
            request: locationId.map { .move(id: id, lotId: lot.id, locationId: $0, count: count) }
        ) {
            if lot.count > 1 {
                Section("\(name), \(lot.count) here") {
                    CountField(title: "Count", count: $count, range: 1...lot.count)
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
                Text(lot.count > 1 ? "To" : "\(name) to")
            } footer: {
                if places.isEmpty { Text("There is no other location yet.") }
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
        ChangeSheet(title: "Expiry date", saveTitle: "Save", request: request) {
            if lot.count > 1 {
                Section("\(name), \(lot.count) here") {
                    CountField(title: "Count", count: $count, range: 1...lot.count)
                }
            }
            Section {
                if lot.expiresOn != nil { Toggle("Expiry date", isOn: $hasDate.animation()) }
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
        FormSheet(title: "Edit parent product", saveTitle: "Save", canSave: canSave, save: save) {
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
        let place = "Place and expiry dates apply to everything put in from now on. What is there already stays as it is."
        guard let minimum = draft.minimum else { return place }
        return "Home shows what is missing. \(minimum.unit == nil ? "" : "Only products with a known size count. ")\(place)"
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

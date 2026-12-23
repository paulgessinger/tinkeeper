import SwiftUI

/// The form for one unknown product.
struct SortEntryView: View {
    @Bindable var entry: SortEntry
    let model: SortingModel
    var position: String?
    /// Saved, skipped or discarded.
    let onFinished: () -> Void

    @State private var editsDetails = false
    @State private var choosesParent = false
    @State private var choosesDate = false
    @State private var asksToDiscard = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private let inset: CGFloat = 20

    var body: some View {
        ScrollView {
            if entry.isPrepared {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 0) {
                        header
                        Theme.shelf.frame(height: 3)
                        details.padding(.horizontal, inset)
                    }
                    parentSection.disabled(entry.isParentFixed)
                    stockSection.padding(.horizontal, inset).disabled(entry.isStockFixed)
                }
                .padding(.vertical, 16)
            } else {
                ProgressView("Looking it up").frame(maxWidth: .infinity).padding(.top, 80)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background)
        .safeAreaInset(edge: .bottom) { footer }
        .navigationTitle(entry.code == nil ? "Add by hand" : "New product")
        .navigationSubtitle(position ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if entry.code != nil {
                ToolbarItem(placement: .primaryAction) {
                    Menu("More", systemImage: "ellipsis") {
                        Button("Not now", systemImage: "clock") {
                            model.skip(entry)
                            onFinished()
                        }
                        Button("Discard", systemImage: "trash", role: .destructive) { asksToDiscard = true }
                    }
                    .disabled(entry.isSaving)
                }
            }
        }
        .confirmationDialog("Discard this product?", isPresented: $asksToDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) {
                Task { if await model.discard(entry) { onFinished() } }
            }
        } message: {
            Text("It is removed from the inbox and not added to the stock.")
        }
        .sheet(isPresented: $choosesParent) { ParentPicker(entry: entry, model: model) }
        .sheet(isPresented: $choosesDate) {
            ExpirySheet(title: entry.title, date: entry.expiresOn) { entry.chooseExpiry($0) }
        }
        .task { await model.prepare(entry) }
        .onChange(of: entry.details.name) { old, new in
            // A new parent starts as a copy, also while the name is still being typed.
            if entry.parent == .new, entry.newParent.name == old { entry.newParent.name = new }
        }
        .onChange(of: entry.message) { _, message in
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
    }

    // MARK: What it is

    private var isFound: Bool { entry.info != nil }
    private var showsFields: Bool { (editsDetails || !isFound) && !entry.isProductFixed && entry.attachTo == nil }

    private var header: some View {
        HStack(alignment: .bottom, spacing: 22) {
            PackageView(shape: entry.details.shape ?? .other, productId: entry.product?.id ?? entry.newProductId, scale: 3.4)
                .frame(minWidth: 72)
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.details.name.trimmed.isEmpty ? (isFound ? "No name" : "New product") : entry.details.name)
                    .font(.wide(.title2))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 4)
                if !brandAndSize.isEmpty { Text(brandAndSize).foregroundStyle(Theme.ink) }
                if let code = entry.code {
                    Text(ScanText.barcode(code)).font(.subheadline.monospacedDigit()).foregroundStyle(Theme.secondary)
                }
                source.padding(.top, 6)
            }
            .padding(.bottom, 16)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, inset)
        .accessibilityElement(children: .combine)
    }

    private var brandAndSize: String {
        [entry.details.brand.trimmed, entry.details.parsedSize.map(ScanText.size) ?? ""]
            .filter { !$0.isEmpty }.joined(separator: ", ")
    }

    @ViewBuilder private var source: some View {
        if entry.product != nil {
            Label("Saved", systemImage: "checkmark").font(.subheadline.weight(.medium)).foregroundStyle(Theme.tint)
        } else if isFound {
            Label("Found in Open Food Facts", systemImage: "checkmark")
                .font(.subheadline.weight(.medium)).foregroundStyle(Theme.tint)
        } else if entry.code != nil {
            Text("Not found, fill in what you know").font(.subheadline.weight(.medium)).foregroundStyle(Theme.attention)
        }
    }

    @ViewBuilder private var details: some View {
        if showsFields {
            field("Name", hint: hint(entry.details.name.trimmed, entry.info?.name)) {
                TextField("Add name", text: $entry.details.name).accessibilityLabel("Name")
            }
            field("Brand", hint: hint(entry.details.brand.trimmed, entry.info?.brand)) {
                TextField("Add brand", text: $entry.details.brand).accessibilityLabel("Brand")
            }
            field("Size", hint: hint(entry.details.parsedSize, entry.info?.size)) {
                HStack {
                    TextField("Add size", text: $entry.details.size)
                        .keyboardType(.decimalPad)
                        .foregroundStyle(entry.details.hasInvalidSize ? Theme.attention : Theme.ink)
                        .accessibilityLabel("Size")
                    Picker("Unit", selection: $entry.details.unit) {
                        ForEach(SortEntry.SizeUnit.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    .fixedSize()
                }
            }
            field("Shape", hint: hint(entry.details.shape, entry.info?.shape)) {
                Picker("Shape", selection: $entry.details.shape) {
                    Text("Not set").tag(PackageShape?.none)
                    ForEach(PackageShape.allCases, id: \.self) { Text(ScanText.name(of: $0)).tag(Optional($0)) }
                }
                .padding(.leading, -12)
                Spacer(minLength: 0)
            }
        } else if !entry.isProductFixed, entry.attachTo == nil {
            Button("Edit details") { editsDetails = true }
                .font(.callout.weight(.semibold))
                .foregroundStyle(Theme.tint)
                .frame(minHeight: 44)
        }
    }

    private func field(_ title: String, hint: String?, @ViewBuilder content: () -> some View) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Text(title).font(.subheadline).foregroundStyle(Theme.secondary)
                .frame(minWidth: 58, alignment: .leading)
                .accessibilityHidden(true)
            content().font(.body.weight(.semibold))
            if let hint { Text(hint).font(.footnote).foregroundStyle(Theme.secondary).fixedSize() }
        }
        .frame(minHeight: 46)
        .overlay(alignment: .bottom) { Theme.hairline.frame(height: 1) }
    }

    /// Where the value of a field comes from.
    private func hint<Value: Equatable>(_ value: Value?, _ original: Value?) -> String? {
        guard let original else { return nil }
        return value == original ? "Open Food Facts" : "Changed"
    }

    // MARK: Where it belongs

    @ViewBuilder private var parentSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(entry.isSuggestion ? "Suggested parent product" : "Parent product")
                .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.secondary)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, inset)
            switch entry.parent {
            case nil:
                VStack(alignment: .leading, spacing: 8) {
                    Text("What it is, regardless of the brand. Its products can stand in for each other.")
                        .font(.subheadline).foregroundStyle(Theme.secondary)
                    Button("Choose parent product", systemImage: "magnifyingglass") { choosesParent = true }
                        .buttonStyle(PillStyle(kind: .attention, height: 44))
                    Button("New parent product", systemImage: "plus") { model.chooseNewParent(for: entry) }
                        .buttonStyle(PillStyle(height: 44))
                }
                .padding(.horizontal, inset).padding(.top, 6)
            case let .existing(parent):
                chosen(parent)
                changeParent
                if !entry.siblings.isEmpty, !entry.isProductFixed { attachMenu.padding(.horizontal, inset) }
            case .new:
                newParent.padding(.horizontal, inset)
                changeParent
            }
            if let minimum = entry.uncountedMinimum { sizeIsWanted(minimum).padding(.horizontal, inset) }
        }
    }

    private func sizeIsWanted(_ minimum: Minimum) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("The minimum is \(StockText.minimum(minimum)). This product only counts towards it with a size in \(minimum.unit == .gram ? "g or kg" : "ml or l").")
                .font(.subheadline).foregroundStyle(Theme.attention)
            if !showsFields {
                Button("Add size") { editsDetails = true }
                    .font(.callout.weight(.semibold)).foregroundStyle(Theme.tint).frame(minHeight: 44)
            }
        }
        .padding(.top, 6)
    }

    private var changeParent: some View {
        Button("Choose another parent product") { choosesParent = true }
            .font(.callout.weight(.semibold)).foregroundStyle(entry.isParentFixed ? Theme.secondary : Theme.tint)
            .frame(minHeight: 44)
            .padding(.horizontal, inset)
    }

    private func chosen(_ parent: ParentSummary) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .bottom, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(parent.name).font(.title2.bold()).foregroundStyle(Theme.ink)
                    Text("\(parent.count) at home, will be \(parent.count + entry.itemCount)")
                        .font(.subheadline).foregroundStyle(Theme.secondary)
                }
                .padding(.bottom, 14)
                Spacer(minLength: 8)
                if !typeSize.isAccessibilitySize { shelf(parent) }
            }
            .padding(.horizontal, inset)
            Theme.shelf.frame(height: 3).padding(.leading, inset)
        }
        .padding(.top, 4)
        .accessibilityElement(children: .combine)
    }

    /// A few of what is there, then the new one with an outline.
    private func shelf(_ parent: ParentSummary) -> some View {
        let standing = parent.packages.flatMap { Array(repeating: $0, count: min($0.count, 2)) }.prefix(2)
        return HStack(alignment: .bottom, spacing: 7) {
            ForEach(Array(standing.enumerated()), id: \.offset) { _, package in
                PackageView(shape: package.shape, productId: package.productId, scale: 1.4)
            }
            PackageView(
                shape: entry.attachTo?.info.shape ?? entry.details.shape ?? .other,
                productId: entry.finalProductId, scale: 1.4)
                .padding(3)
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.tint, lineWidth: 2.5) }
        }
    }

    private var attachMenu: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Is it one you know already?").font(.subheadline).foregroundStyle(Theme.secondary)
            Menu {
                Picker("Product", selection: $entry.attachTo) {
                    Text("No, a new product").tag(Product?.none)
                    ForEach(entry.siblings) {
                        Text(ScanText.title($0.info, fallback: $0.displayName)).tag(Optional($0))
                    }
                }
            } label: {
                dropDown(entry.attachTo.map { ScanText.title($0.info, fallback: $0.displayName) } ?? "No, a new product")
            }
        }
        .padding(.top, 4)
    }

    private var newParent: some View {
        VStack(alignment: .leading, spacing: 0) {
            field("Name", hint: nil) {
                TextField("Canned tomatoes", text: $entry.newParent.name).accessibilityLabel("Name of the parent product")
            }
            field("Kept in", hint: nil) {
                locationMenu(entry.newParent.defaultLocationId) { model.setDefaultLocation($0, for: entry) }
                    .accessibilityLabel("Usually kept in")
                Spacer(minLength: 0)
            }
            Toggle("Keep a minimum at home", isOn: Binding {
                entry.newParent.minimum != nil
            } set: { entry.newParent.minimum = $0 ? MinimumDraft() : nil })
                .frame(minHeight: 50)
            if let minimum = entry.newParent.minimum {
                HStack {
                    Text("At least").foregroundStyle(Theme.secondary)
                    Spacer()
                    if minimum.unit == nil {
                        CountStepper(count: minimum.count, label: "Minimum", minimum: 1) {
                            entry.newParent.minimum?.count = max(1, minimum.count + $0)
                        }
                    } else {
                        AmountField(title: "Amount", amount: Binding { minimum.amount } set: { entry.newParent.minimum?.amount = $0 })
                            .multilineTextAlignment(.trailing)
                            .font(.body.weight(.semibold))
                            .accessibilityLabel("Minimum")
                    }
                    Picker("Counted in", selection: Binding { minimum.unit } set: { entry.newParent.minimum?.unit = $0 }) {
                        MinimumDraft.unitChoices
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                .frame(minHeight: 50)
            }
            Theme.hairline.frame(height: 1)
            Toggle("Ask for an expiry date", isOn: $entry.newParent.asksForExpiry).frame(minHeight: 50)
            Theme.hairline.frame(height: 1)
        }
        .tint(Theme.tint)
    }

    // MARK: What goes into the stock

    private var asksForExpiry: Bool {
        switch entry.parent {
        case let .existing(parent): parent.asksForExpiry
        case .new: entry.newParent.asksForExpiry
        case nil: false
        }
    }

    private var expiryText: String? {
        entry.hasSeveralDates ? "As scanned" : entry.expiresOn.map(ScanText.date)
    }

    private var stockSection: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14)) : AnyLayout(HStackLayout(alignment: .top, spacing: 0))
        return VStack(alignment: .leading, spacing: 18) {
            layout {
                column("Count") {
                    CountStepper(count: entry.scans, minimum: entry.minimumScans) {
                        entry.scans = max(entry.minimumScans, entry.scans + $0)
                    }
                        .padding(.vertical, 3)
                }
                column("Location", hasLine: true) {
                    locationMenu(entry.locationId) { model.setLocation($0, for: entry) }
                }
                column("Expiry", hasLine: true) {
                    Button { choosesDate = true } label: {
                        Text(expiryText ?? "Add date")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(
                                expiryText != nil ? Theme.ink : asksForExpiry ? Theme.attention : Theme.tint)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Expiry date")
                    .accessibilityValue(expiryText ?? "None")
                }
            }
            if entry.olderScans > 0 {
                Text("\(entry.olderScans) of them waited since an earlier session.")
                    .font(.subheadline).foregroundStyle(Theme.secondary)
            }
            if entry.code != nil {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.itemsPerScan == 1 ? "This barcode is one item" : "This barcode is a pack of \(entry.itemsPerScan)")
                            .font(.callout.weight(.medium)).foregroundStyle(Theme.ink)
                        if entry.itemsPerScan > 1 {
                            Text("\(entry.scans) × \(entry.itemsPerScan) = \(entry.itemCount) items")
                                .font(.subheadline).foregroundStyle(Theme.secondary)
                        }
                    }
                    Spacer()
                    CountStepper(count: entry.itemsPerScan, label: "Items per barcode", minimum: 1) {
                        entry.itemsPerScan = max(1, entry.itemsPerScan + $0)
                    }
                }
            }
        }
    }

    private func column(_ title: String, hasLine: Bool = false, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline).foregroundStyle(Theme.secondary).accessibilityHidden(true)
            content()
        }
        .padding(.leading, hasLine && !typeSize.isAccessibilitySize ? 14 : 0)
        .overlay(alignment: .leading) {
            if hasLine, !typeSize.isAccessibilitySize { Theme.hairline.frame(width: 1) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func locationMenu(_ selection: UUID?, choose: @escaping (UUID) -> Void) -> some View {
        let name = model.locations.first { $0.id == selection }?.name
        return Menu {
            ForEach(model.locations) { location in
                Toggle(location.name, isOn: Binding { location.id == selection } set: { _ in choose(location.id) })
            }
        } label: {
            dropDown(name ?? "Choose")
        }
        .accessibilityLabel("Location")
        .accessibilityValue(name ?? "None")
    }

    private func dropDown(_ text: String) -> some View {
        HStack(spacing: 5) {
            Text(text).font(.callout.weight(.semibold)).foregroundStyle(Theme.ink)
            Image(systemName: "chevron.down").font(.caption.weight(.bold)).foregroundStyle(Theme.secondary)
        }
        .frame(minHeight: 44)
        .contentShape(.rect)
    }

    // MARK: Saving

    private var footer: some View {
        VStack(spacing: 10) {
            if let message = entry.message {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.medium)).foregroundStyle(Theme.attention)
            } else if entry.code != nil, entry.parent != nil, !typeSize.isAccessibilitySize {
                Text("Next time, this barcode is added without asking.")
                    .font(.subheadline).foregroundStyle(Theme.secondary)
            }
            Button {
                Task { if await model.save(entry) { onFinished() } }
            } label: {
                Text(saveTitle)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .opacity(entry.isSaving ? 0 : 1)
                    .overlay { if entry.isSaving { ProgressView().tint(Theme.onTint) } }
            }
            .buttonStyle(PillStyle(kind: .tint, height: 52, isWide: true))
            .disabled(entry.isSaving || !entry.isPrepared || entry.problem != nil)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, inset)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(Theme.background)
    }

    private var saveTitle: String {
        if entry.hasStarted, entry.message != nil { return "Try again" }
        guard let name = entry.parentName, !name.isEmpty else { return "Add" }
        return "Add to \(name)"
    }
}

/// Finds a parent product, or starts a new one.
private struct ParentPicker: View {
    let entry: SortEntry
    let model: SortingModel
    @State private var query = ""
    @State private var results: [ParentSummary]?
    @State private var failure: String?
    @State private var attempt = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Button {
                    model.chooseNewParent(for: entry, named: query)
                    dismiss()
                } label: {
                    Label(query.trimmed.isEmpty ? "New parent product" : "New: “\(query.trimmed)”", systemImage: "plus")
                        .font(.body.weight(.semibold)).foregroundStyle(Theme.tint).frame(minHeight: 32)
                }
                if let failure {
                    VStack(alignment: .leading) {
                        Text(failure).foregroundStyle(Theme.attention)
                        Button("Try again") { attempt += 1 }.buttonStyle(PillStyle())
                    }
                }
                ForEach(results ?? []) { parent in
                    Button {
                        Task { await model.choose(parent, for: entry) }
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(parent.name).font(.body.weight(.semibold)).foregroundStyle(Theme.ink)
                                Text("\(parent.count) at home").font(.subheadline).foregroundStyle(Theme.secondary)
                            }
                            Spacer()
                            if case let .existing(chosen) = entry.parent, chosen.id == parent.id {
                                Image(systemName: "checkmark").foregroundStyle(Theme.tint)
                            }
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
            .listStyle(.plain)
            .overlay { if results == nil, failure == nil { ProgressView() } }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Canned tomatoes")
            .navigationTitle("Parent product")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
            }
            .task(id: "\(attempt) \(query)") {
                if results != nil, (try? await Task.sleep(for: .milliseconds(200))) == nil { return }
                do {
                    let found = try await model.parents(matching: query.trimmed)
                    if !Task.isCancelled { (results, failure) = (found, nil) }
                } catch {
                    if !Task.isCancelled { failure = error.localizedDescription }
                }
            }
        }
    }
}

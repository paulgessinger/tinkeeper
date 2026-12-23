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
                ProgressView(.scanLookingUp).frame(maxWidth: .infinity).padding(.top, 80)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background)
        .safeAreaInset(edge: .bottom) { footer }
        .navigationTitle(entry.code == nil ? .scanAddByHand : .scanNewProduct)
        .navigationSubtitle(position ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if entry.code != nil {
                ToolbarItem(placement: .primaryAction) {
                    Menu(.commonMore, systemImage: "ellipsis") {
                        Button(.sortNotNow, systemImage: "clock") {
                            model.skip(entry)
                            onFinished()
                        }
                        Button(.sortDiscard, systemImage: "trash", role: .destructive) { asksToDiscard = true }
                    }
                    .disabled(entry.isSaving)
                }
            }
        }
        .confirmationDialog(.sortDiscardQuestion, isPresented: $asksToDiscard, titleVisibility: .visible) {
            Button(.sortDiscard, role: .destructive) {
                Task { if await model.discard(entry) { onFinished() } }
            }
        } message: {
            Text(.sortDiscardHint)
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
                name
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

    private var name: Text {
        if !entry.details.name.trimmed.isEmpty { return Text(entry.details.name) }
        return Text(isFound ? .sortNoName : .scanNewProduct)
    }

    private var brandAndSize: String {
        [entry.details.brand.trimmed, entry.details.parsedSize.map(ScanText.size) ?? ""]
            .filter { !$0.isEmpty }.joined(separator: ", ")
    }

    @ViewBuilder private var source: some View {
        if entry.product != nil {
            Label(.sortSaved, systemImage: "checkmark").font(.subheadline.weight(.medium)).foregroundStyle(Theme.tint)
        } else if isFound {
            Label(.sortFound, systemImage: "checkmark")
                .font(.subheadline.weight(.medium)).foregroundStyle(Theme.tint)
        } else if entry.code != nil {
            Text(.sortNotFound).font(.subheadline.weight(.medium)).foregroundStyle(Theme.attention)
        }
    }

    @ViewBuilder private var details: some View {
        if showsFields {
            FieldList {
                ProductFields(details: $entry.details, productId: entry.newProductId, original: entry.info)
            }
        } else if !entry.isProductFixed, entry.attachTo == nil {
            Button(.sortDetails) { editsDetails = true }
                .font(.callout.weight(.semibold))
                .foregroundStyle(Theme.tint)
                .frame(minHeight: 44)
        }
    }

    // MARK: Where it belongs

    @ViewBuilder private var parentSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(entry.isSuggestion ? .sortSuggestedParent : .parentProduct)
                .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.secondary)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, inset)
            switch entry.parent {
            case nil:
                VStack(alignment: .leading, spacing: 8) {
                    Text(.sortParentHint)
                        .font(.subheadline).foregroundStyle(Theme.secondary)
                    Button(.sortChooseParent, systemImage: "magnifyingglass") { choosesParent = true }
                        .buttonStyle(PillStyle(kind: .attention, height: 44))
                    Button(.sortNewParent, systemImage: "plus") { model.chooseNewParent(for: entry) }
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
            Text(minimum.unit == .gram
                ? .sortSizeWantedWeight(minimum: StockText.minimum(minimum))
                : .sortSizeWantedVolume(minimum: StockText.minimum(minimum)))
                .font(.subheadline).foregroundStyle(Theme.attention)
            if !showsFields {
                Button(.fieldSizeAdd) { editsDetails = true }
                    .font(.callout.weight(.semibold)).foregroundStyle(Theme.tint).frame(minHeight: 44)
            }
        }
        .padding(.top, 6)
    }

    private var changeParent: some View {
        Button(.sortChooseOther) { choosesParent = true }
            .font(.callout.weight(.semibold)).foregroundStyle(entry.isParentFixed ? Theme.secondary : Theme.tint)
            .frame(minHeight: 44)
            .padding(.horizontal, inset)
    }

    private func chosen(_ parent: ParentSummary) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .bottom, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(parent.name).font(.title2.bold()).foregroundStyle(Theme.ink)
                    Text(.sortWillBe(count: parent.count, total: parent.count + entry.itemCount))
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
            Text(.sortKnownQuestion).font(.subheadline).foregroundStyle(Theme.secondary)
            Menu {
                Picker(.product, selection: $entry.attachTo) {
                    Text(.sortKnownNo).tag(Product?.none)
                    ForEach(entry.siblings) {
                        Text(ScanText.title($0.info, fallback: $0.displayName)).tag(Optional($0))
                    }
                }
            } label: {
                dropDown(
                    entry.attachTo.map { ScanText.title($0.info, fallback: $0.displayName) } ?? String(localized: .sortKnownNo))
            }
        }
        .padding(.top, 4)
    }

    private var newParent: some View {
        FieldList {
            ParentFields(
                draft: $entry.newParent,
                locationId: Binding { entry.newParent.defaultLocationId } set: { id in
                    if let id { model.setDefaultLocation(id, for: entry) }
                },
                locations: model.locations)
        }
    }

    // MARK: What goes into the stock

    private var asksForExpiry: Bool {
        switch entry.parent {
        case let .existing(parent): parent.asksForExpiry
        case .new: entry.newParent.asksForExpiry
        case nil: false
        }
    }

    /// Taking away the last one. Not possible while several dates need all of them.
    private var canDiscard: Bool { entry.code != nil && entry.minimumScans == 1 }

    private var expiryText: String? {
        entry.hasSeveralDates ? String(localized: .sortAsScanned) : entry.expiresOn.map(ScanText.date)
    }

    private var stockSection: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14)) : AnyLayout(HStackLayout(alignment: .top, spacing: 0))
        return VStack(alignment: .leading, spacing: 18) {
            layout {
                column(.fieldCount) {
                    CountStepper(
                        count: entry.scans, minimum: canDiscard ? 0 : entry.minimumScans, lastIcon: canDiscard ? "trash" : nil
                    ) {
                        if canDiscard, entry.scans + $0 < 1 { asksToDiscard = true } else { entry.scans += $0 }
                    }
                        .padding(.vertical, 3)
                }
                column(.fieldLocation, hasLine: true) {
                    locationMenu(entry.locationId) { model.setLocation($0, for: entry) }
                }
                column(.fieldExpiry, hasLine: true) {
                    Button { choosesDate = true } label: {
                        Text(expiryText ?? String(localized: .sortAddDate))
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(
                                expiryText != nil ? Theme.ink : asksForExpiry ? Theme.attention : Theme.tint)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(.fieldExpiryDate)
                    .accessibilityValue(expiryText ?? String(localized: .fieldExpiryDateNone))
                }
            }
            if entry.olderScans > 0 {
                Text(.sortOlderScans(count: entry.olderScans))
                    .font(.subheadline).foregroundStyle(Theme.secondary)
            }
            if entry.code != nil {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.itemsPerScan == 1 ? .sortBarcodeOne : .sortBarcodePack(count: entry.itemsPerScan))
                            .font(.callout.weight(.medium)).foregroundStyle(Theme.ink)
                        if entry.itemsPerScan > 1 {
                            Text(.sortItemsTotal(scans: entry.scans, pack: entry.itemsPerScan, count: entry.itemCount))
                                .font(.subheadline).foregroundStyle(Theme.secondary)
                        }
                    }
                    Spacer()
                    CountStepper(count: entry.itemsPerScan, label: .sortItemsPerBarcode, minimum: 1) {
                        entry.itemsPerScan = max(1, entry.itemsPerScan + $0)
                    }
                }
            }
        }
    }

    private func column(_ title: LocalizedStringResource, hasLine: Bool = false, @ViewBuilder content: () -> some View) -> some View {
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
            dropDown(name ?? String(localized: .fieldLocationChoose))
        }
        .accessibilityLabel(.fieldLocation)
        .accessibilityValue(name ?? String(localized: .fieldLocationNone))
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
                Text(.sortNextTime)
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

    private var saveTitle: LocalizedStringResource {
        if entry.hasStarted, entry.message != nil { return .commonTryAgain }
        guard let name = entry.parentName, !name.isEmpty else { return .sortAdd }
        return .sortAddTo(parent: name)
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
                    Label(query.trimmed.isEmpty ? .sortNewParent : .sortNameNew(name: query.trimmed), systemImage: "plus")
                        .font(.body.weight(.semibold)).foregroundStyle(Theme.tint).frame(minHeight: 32)
                }
                if let failure {
                    VStack(alignment: .leading) {
                        Text(failure).foregroundStyle(Theme.attention)
                        Button(.commonTryAgain) { attempt += 1 }.buttonStyle(PillStyle())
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
                                Text(.countAtHome(count: parent.count)).font(.subheadline).foregroundStyle(Theme.secondary)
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
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: .parentNameExample)
            .navigationTitle(.parentProduct)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel, systemImage: "xmark") { dismiss() }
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

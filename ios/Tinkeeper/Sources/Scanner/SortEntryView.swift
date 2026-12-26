import SwiftUI

/// The form before it is known what the product is.
struct SortEntrySkeleton: View {
    var delay = Skeleton.delay

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .bottom, spacing: 22) {
                    SkeletonBlock(72, 116)
                    VStack(alignment: .leading, spacing: 4) {
                        SkeletonLine(190, .title2)
                        SkeletonLine(120, .body)
                        SkeletonLine(130, .subheadline)
                        // Asking Open Food Facts can take a few seconds.
                        Text(.scanLookingUp).font(.subheadline.weight(.medium)).foregroundStyle(Theme.secondary)
                            .padding(.top, 6)
                    }
                    .padding(.bottom, 16)
                }
                .padding(.horizontal, 20)
                Rectangle().fill(Theme.fill).frame(height: 3)
                SkeletonLine(110, .callout).frame(minHeight: 44).padding(.horizontal, 20)
            }
            VStack(alignment: .leading, spacing: 6) {
                SkeletonLine(120, .subheadline)
                SkeletonLine(180, .title2)
                SkeletonLine(140, .subheadline)
                Rectangle().fill(Theme.fill).frame(height: 3)
            }
            .padding(.leading, 20)
            HStack(alignment: .top, spacing: 24) {
                ForEach([96, 80, 90], id: \.self) { width in
                    VStack(alignment: .leading, spacing: 6) {
                        SkeletonLine(56, .subheadline)
                        SkeletonBlock(width, 36)
                    }
                }
            }
            .padding(.horizontal, 20)
        }
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .skeletonPulse(after: delay)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(.scanLookingUp)
    }
}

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
    @State private var contribution: Contribution?
    @State private var enlarges = false
    @State private var photographs = false
    @State private var parentToRename: ParentSummary?
    @Environment(\.dynamicTypeSize) private var typeSize

    private let inset: CGFloat = 20

    var body: some View {
        ScrollView {
            if entry.isPrepared {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 0) {
                        header
                        Theme.shelf.frame(height: 3)
                        photoText.padding(.horizontal, inset)
                        details.padding(.horizontal, inset)
                    }
                    parentSection.disabled(entry.isParentFixed)
                    stockSection.padding(.horizontal, inset).disabled(entry.isStockFixed)
                }
                .padding(.vertical, 16)
            }
        }
        .skeleton(isLoading: !entry.isPrepared) { SortEntrySkeleton(delay: .zero) }
        .scrollDisabled(!entry.isPrepared)
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background)
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        .navigationTitle(.scanNewProduct)
        .navigationSubtitle(position ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if entry.code != nil {
                ToolbarItem(placement: .primaryAction) {
                    Menu(.commonMore, systemImage: "ellipsis") {
                        Button(.sortNotNow, systemImage: "clock") {
                            model.skip(entry)
                            finish()
                        }
                        Button(.sortDiscard, systemImage: "trash", role: .destructive) { asksToDiscard = true }
                    }
                    .disabled(entry.isSaving || entry.state != .waiting)
                }
            }
        }
        .confirmationDialog(.sortDiscardQuestion, isPresented: $asksToDiscard, titleVisibility: .visible) {
            Button(.sortDiscard, role: .destructive) {
                Task { if await model.discard(entry) { finish() } }
            }
        } message: {
            Text(.sortDiscardHint)
        }
        .sheet(isPresented: $choosesParent) {
            ParentPicker(chosenId: chosenParentId, search: model.parents(matching:), newName: { $0 }) { parent in
                Task { await model.choose(parent, for: entry) }
            } create: {
                model.chooseNewParent(for: entry, named: $0)
            }
        }
        .sheet(isPresented: $choosesDate) {
            ExpirySheet(title: entry.title, date: entry.expiresOn) { entry.chooseExpiry($0) }
        }
        .sheet(item: $parentToRename) {
            entry.parentToRename = nil
            onFinished()
        } content: { parent in
            RenameParentSheet(api: model.api, parent: parent) { updated in
                let ref = ParentRef(id: updated.id, name: updated.name)
                for other in model.entries {
                    if case let .existing(chosen) = other.parent, chosen.id == updated.id {
                        other.parent = .existing(updated)
                    }
                    if other.product?.parent.id == updated.id {
                        other.product?.parent = ref
                    }
                }
            }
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

    /// Of Open Food Facts, or of the photo if there is nothing.
    private var offered: ProductInfo? { entry.info ?? entry.onPhoto }
    private var offeredFrom: FieldSource { entry.info == nil ? .photo : .openFoodFacts }

    /// Stands where the drawing is otherwise, which the shape and the colours below show anyway.
    private func photo(_ photo: PackagePhoto) -> some View {
        Button { enlarges = true } label: {
            PhotoView(photo: photo).frame(width: 96, height: 128).clipShape(.rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(.photoOfPackage)
        .padding(.bottom, 16)
        .sheet(isPresented: $enlarges) { PhotoSheet(title: entry.title, photo: photo) }
    }

    /// A photo on purpose, as the one from scanning is often of the wrong side.
    @ViewBuilder private var photoText: some View {
        if entry.isReadingPhoto {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(.photoReading)
            }
            .font(.subheadline).foregroundStyle(Theme.secondary).frame(minHeight: 48)
            .accessibilityElement(children: .combine)
        } else if !isFound, canEdit, entry.code != nil, PackageCamera.isAvailable {
            VStack(alignment: .leading, spacing: 0) {
                Button(entry.onPhoto == nil ? .photoFillIn : .photoRetake, systemImage: "camera", action: takePhoto)
                    .font(.callout.weight(.semibold)).foregroundStyle(Theme.tint).frame(minHeight: 48)
                if entry.isPhotoUnreadable {
                    Text(.photoUnreadable).font(.footnote).foregroundStyle(Theme.secondary).padding(.bottom, 12)
                }
            }
            .fullScreenCover(isPresented: $photographs) { PackageCamera(onPhoto: read).ignoresSafeArea() }
        }
    }

    private func takePhoto() {
        #if DEBUG && targetEnvironment(simulator)
        if let image = PackageCamera.standIn { return read(image) }
        #endif
        photographs = true
    }

    private func read(_ image: UIImage) {
        Task {
            guard let photo = await PackagePhoto.byHand(image) else { return }
            await model.readPhoto(photo, of: entry)
            if entry.isPhotoUnreadable { AccessibilityNotification.Announcement(String(localized: .photoUnreadable)).post() }
        }
    }

    private var isFound: Bool { entry.info != nil }
    private var canEdit: Bool { !entry.isProductFixed && entry.attachTo == nil }
    private var showsFields: Bool { (editsDetails || !isFound) && canEdit }

    private var header: some View {
        HStack(alignment: .bottom, spacing: 22) {
            if let photo = model.photo(of: entry) {
                self.photo(photo)
            } else {
                PackageView(
                    shape: entry.details.shape ?? .other, look: entry.details.look,
                    productId: entry.product?.id ?? entry.newProductId, scale: 3.4)
                    .frame(minWidth: 72)
            }
            VStack(alignment: .leading, spacing: 4) {
                if canEdit {
                    NameField(details: $entry.details, prompt: parentAsName, lookedUp: offered, source: offeredFrom)
                } else {
                    name
                        .font(.wide(.title2))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 4)
                }
                VStack(alignment: .leading, spacing: 4) {
                    if !brandAndSize.isEmpty { Text(brandAndSize).foregroundStyle(Theme.ink) }
                    if let code = entry.code {
                        Text(ScanText.barcode(code)).font(.subheadline.monospacedDigit()).foregroundStyle(Theme.secondary)
                    }
                    source.padding(.top, 6)
                }
                .accessibilityElement(children: .combine)
            }
            .padding(.bottom, 16)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, inset)
    }

    private var name: Text {
        if let name = entry.shownName { return Text(name) }
        return Text(isFound ? .sortNoName : .scanNewProduct)
    }

    private var brandAndSize: String {
        [entry.details.brand.trimmed, entry.details.parsedSize.map(StockText.size) ?? ""]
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
                ProductFields(
                    details: $entry.details, productId: entry.newProductId, lookedUp: offered, source: offeredFrom,
                    showsName: false)
            }
            if let missing = entry.contribution {
                Button(.contributeAdd, systemImage: "square.and.arrow.up") { contribution = missing }
                    .font(.callout.weight(.semibold)).foregroundStyle(Theme.tint).frame(minHeight: 44)
                    .sheet(item: $contribution) { ContributionSheet(contribution: $0) }
            }
            if let parentAsName {
                Text(.productNameHint(parent: parentAsName))
                    .font(.footnote).foregroundStyle(Theme.secondary).padding(.top, 8)
            }
        } else if canEdit {
            Button(.sortDetails) { editsDetails = true }
                .font(.callout.weight(.semibold))
                .foregroundStyle(Theme.tint)
                .frame(minHeight: 44)
        }
    }

    /// Loose food rarely has a name besides that of its parent product.
    private var parentAsName: String? {
        entry.code == nil ? entry.parentName.flatMap { $0.isEmpty ? nil : $0 } : nil
    }

    // MARK: Where it belongs

    @ViewBuilder private var parentSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            ParentProductLabel(title: entry.isSuggestion ? .sortSuggestedParent : .parentProduct)
                .padding(.horizontal, inset)
            switch entry.parent {
            case nil:
                // Offers a new one too.
                Button(.sortChooseParent, systemImage: "magnifyingglass") { choosesParent = true }
                    .buttonStyle(PillStyle(kind: .attention, height: 44))
                    .padding(.horizontal, inset).padding(.top, 6)
            case let .existing(parent):
                chosen(parent)
                if !entry.isParentGiven { changeParent }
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
            Text(StockText.sizeWanted(minimum, asksForWeight: entry.asksForWeight))
                .font(.subheadline).foregroundStyle(Theme.attention)
            if !showsFields {
                Button(.fieldSizeAdd) { editsDetails = true }
                    .font(.callout.weight(.semibold)).foregroundStyle(Theme.tint).frame(minHeight: 44)
            }
        }
        .padding(.top, 6)
    }

    private var chosenParentId: UUID? {
        if case let .existing(parent) = entry.parent { parent.id } else { nil }
    }

    private var changeParent: some View {
        Button(.sortChooseOther) { choosesParent = true }
            .multilineTextAlignment(.leading)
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
                PackageView(shape: package.shape, look: package.look, productId: package.productId, scale: 1.4)
            }
            PackageView(
                shape: entry.attachTo?.info.shape ?? entry.details.shape ?? .other,
                look: entry.attachTo.map(\.info.look) ?? entry.details.look,
                productId: entry.finalProductId, scale: 1.4)
                .padding(3)
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.tint, lineWidth: 2.5) }
        }
    }

    private var attachMenu: some View {
        let chosen = entry.attachTo.map { ScanText.title($0.info, fallback: $0.displayName) } ?? String(localized: .sortKnownNo)
        return VStack(alignment: .leading, spacing: 2) {
            Text(.sortKnownQuestion).font(.subheadline).foregroundStyle(Theme.secondary).accessibilityHidden(true)
            Menu {
                Picker(.product, selection: $entry.attachTo) {
                    Text(.sortKnownNo).tag(Product?.none)
                    ForEach(entry.siblings) {
                        Text(ScanText.title($0.info, fallback: $0.displayName)).tag(Optional($0))
                    }
                }
            } label: {
                dropDown(chosen)
            }
            .accessibilityLabel(.sortKnownQuestion)
            .accessibilityValue(chosen)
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
                locations: model.locations, comesInPieces: entry.comesInPieces)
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
            if entry.asksForWeight {
                VStack(alignment: .leading, spacing: 8) {
                    FieldList {
                        FieldRow(title: .weightOfOne) { WeightField(weight: $entry.weight) }
                    }
                    WeightNote(weight: entry.weight, count: entry.itemCount, read: entry.readWeight).font(.subheadline)
                }
                .transition(.opacity)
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
                    .accessibilityElement(children: .combine)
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
                .accessibilityHidden(true)
        }
        .frame(minHeight: 44)
        .contentShape(.rect)
    }

    // MARK: Saving

    private var footer: some View {
        // The form scrolls behind it, so only the note and the button have a background.
        VStack(spacing: 6) {
            Group {
                if let message = entry.message {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.medium)).foregroundStyle(Theme.attention)
                } else if entry.code != nil, entry.parent != nil, !typeSize.isAccessibilitySize {
                    Text(.sortNextTime)
                        .font(.subheadline).foregroundStyle(Theme.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(Theme.background, in: .rect(cornerRadius: 14))
            Button {
                Task {
                    guard await model.save(entry) else { return }
                    finish()
                }
            } label: {
                Text(saveTitle)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .opacity(entry.isSaving ? 0 : 1)
                    .overlay { if entry.isSaving { ProgressView().tint(Theme.onTint).accessibilityHidden(true) } }
            }
            .buttonStyle(PillStyle(kind: .tint, height: 52, isWide: true))
            .disabled(entry.isSaving || entry.state != .waiting || !entry.isPrepared || entry.problem != nil)
            // Translucent while disabled
            .background(Theme.background, in: .capsule)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, inset)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
    }

    private func finish() {
        if let parent = entry.parentToRename {
            parentToRename = parent
        } else {
            onFinished()
        }
    }

    private var saveTitle: LocalizedStringResource {
        if entry.hasStarted, entry.message != nil { return .commonTryAgain }
        guard let name = entry.parentName, !name.isEmpty else { return .sortAdd }
        return .sortAddTo(parent: name)
    }
}

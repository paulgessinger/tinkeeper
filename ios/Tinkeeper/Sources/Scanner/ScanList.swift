import SwiftUI

/// The white panel below the camera.
struct ScanList: View {
    let session: ScanSession
    let isFinishing: Bool
    let onExpiry: (ScanRow) -> Void
    let onWeight: (ScanRow) -> Void
    let onSort: (ScanRow) -> Void
    let onParent: (ParentRef) -> Void
    let onPhoto: (ScanRow) -> Void
    let onDone: () -> Void
    /// Shows its location and date for changing. The newest one unless another was tapped.
    @State private var opened: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    private var openRow: UUID? { opened ?? session.rows.first?.id }

    /// Everything that changes the height of a row, so that it does so smoothly.
    private struct Look: Equatable {
        let id: UUID
        let isOpen: Bool
        let phase: ScanRow.Phase
        let isEmpty: Bool
        let hasDate: Bool
        let wantsExpiry: Bool
        let hasWeight: Bool
        let wantsWeight: Bool
        let failure: String?
        let notice: String?

        init(_ row: ScanRow, isOpen: Bool) {
            id = row.id
            self.isOpen = isOpen
            phase = row.phase
            isEmpty = row.target.count == 0
            hasDate = row.expiresOn != nil
            wantsExpiry = row.wantsExpiry
            hasWeight = row.weight != nil || row.readWeight != nil
            wantsWeight = row.wantsWeight
            failure = row.failure
            notice = row.notice
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if session.isOffline || session.hasWaitingRows { offline }
            if session.rows.isEmpty {
                ContentUnavailableView(
                    .scanEmpty, systemImage: "barcode.viewfinder", description: Text(session.mode.hint))
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(session.rows) { row in
                            ScanRowView(
                                row: row, session: session, isOpen: row.id == openRow,
                                onExpiry: { onExpiry(row) }, onWeight: { onWeight(row) }, onSort: { onSort(row) },
                                onParent: onParent, onPhoto: { onPhoto(row) },
                                onOpen: { opened = openRow == row.id ? nil : row.id })
                                .background(Theme.background)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    if row.phase != .lookingUp {
                                        Button(discardTitle(row), systemImage: discardIcon(row)) { session.discard(row) }
                                            .tint(putsBack(row) ? Theme.brand : .red)
                                    }
                                }
                                // Moves as one piece while the rows above it change their height.
                                .geometryGroup()
                                .transition(.opacity)
                        }
                    }
                    .padding(.bottom, 24)
                }
                .swipeActionsContainer()
                .scrollEdgeEffectStyle(.soft, for: .bottom)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            UnevenRoundedRectangle(topLeadingRadius: 34, topTrailingRadius: 34)
                .fill(Theme.background)
                .shadow(color: .black.opacity(0.18), radius: 15, y: -8)
                .ignoresSafeArea(edges: .bottom)
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: session.rows.map { Look($0, isOpen: $0.id == openRow) })
        .onChange(of: session.rows.first?.id) { opened = nil }
    }

    /// Without what it did, taking out is putting back.
    private func putsBack(_ row: ScanRow) -> Bool {
        row.phase == .counting && row.direction == .takeOut && row.target.count > 0
    }

    private func discardTitle(_ row: ScanRow) -> LocalizedStringResource {
        if putsBack(row) { return .scanPutBack }
        return row.phase == .counting && row.target.count > 0 ? .scanDiscard : .scanRemove
    }

    private func discardIcon(_ row: ScanRow) -> String { putsBack(row) ? "arrow.uturn.backward" : "trash" }

    private var offline: some View {
        HStack(spacing: 12) {
            Image(systemName: "wifi.slash").foregroundStyle(Theme.secondary).accessibilityHidden(true)
            Text(.scanOfflineHint)
                .font(.footnote)
                .foregroundStyle(Theme.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(.scanSendNow) { session.sendAllAgain() }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.tint)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
                .buttonStyle(.plain)
                .disabled(!session.hasWaitingRows)
        }
        .padding(.horizontal, 16)
        .background(Theme.fill, in: .rect(cornerRadius: 16))
        .padding(.horizontal, 20)
        .padding(.bottom, 6)
    }

    private var header: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Text(.scanItemsScanned(count: session.itemCount))
                .font(.title3.bold())
                .foregroundStyle(Theme.ink)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            if typeSize.isAccessibilitySize {
                // Undo is only its icon where both names do not fit.
                ViewThatFits(in: .horizontal) {
                    headerButtons
                    headerButtons.labelStyle(.iconOnly)
                }
            } else {
                // The longer name of the other button needs the room.
                if session.newProducts > 0 {
                    headerButtons.labelStyle(.iconOnly).fixedSize()
                } else {
                    headerButtons.fixedSize()
                }
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, 16)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }

    private var headerButtons: some View {
        HStack(spacing: 8) {
            Button(.commonUndo, systemImage: "arrow.uturn.backward") { session.undoLast() }
                .buttonStyle(PillStyle())
                .disabled(!session.canUndo)
                .accessibilityHint(.scanUndoHint)
            Button(action: onDone) {
                Text(session.newProducts > 0 ? .scanFillInNew(count: session.newProducts) : .commonDone).opacity(isFinishing ? 0 : 1).overlay { if isFinishing { ProgressView().tint(Theme.onTint) } }
            }
            .buttonStyle(PillStyle(kind: .tint))
            .disabled(isFinishing)
        }
    }
}

private struct ScanRowView: View {
    let row: ScanRow
    let session: ScanSession
    let isOpen: Bool
    let onExpiry: () -> Void
    let onWeight: () -> Void
    let onSort: () -> Void
    let onParent: (ParentRef) -> Void
    let onPhoto: () -> Void
    let onOpen: () -> Void
    @State private var showsBusy = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if let photo, row.needsPhoto == true {
                Button(action: onPhoto) { PhotoView(photo: photo).frame(width: 44, height: 52).clipShape(.rect(cornerRadius: 8)) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(.photoOfPackage)
                    .padding(.leading, -4)
            } else {
                PackageView(
                    shape: row.info?.shape ?? .other, look: row.info?.look,
                    productId: row.product?.id ?? row.sortedProductId ?? row.id, isMissing: isMissing)
                    .frame(width: 40, height: 44, alignment: .bottom)
            }
            VStack(alignment: .leading, spacing: 8) {
                summary
                question
                if case let .failed(message) = failure { failed(message) }
                if let notice = row.notice {
                    Label(notice, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(Theme.attention)
                }
                if row.phase == .counting || row.phase == .waiting { details }
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, 16)
        .padding(.vertical, 10)
        .background(isOpen ? Theme.tint.opacity(0.08) : .clear)
        .overlay(alignment: .bottom) {
            if !isOpen { Theme.hairline.frame(height: 1).padding(.leading, 20) }
        }
        .accessibilityElement(children: .contain)
    }

    private var photo: PackagePhoto? { session.photos[row.code] }

    // MARK: Name and count

    private var summary: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(ScanText.title(of: row))
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                if let parent = row.parent {
                    HStack(spacing: 5) {
                        Button { onParent(parent) } label: {
                            PartOfLabel(parent: parent.name).padding(.vertical, 12).contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .padding(.vertical, -12)
                        .accessibilityHint(.parentOpenHint)
                        busy
                    }
                }
                if !subtitle.isEmpty {
                    HStack(spacing: 5) {
                        Text(subtitle).font(.subheadline).foregroundStyle(Theme.secondary)
                        if row.parent == nil { busy }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            // Behind the texts, as the one in the middle is a button of its own.
            .background {
                Button(action: onOpen) { Color.clear.contentShape(.rect) }
                    .buttonStyle(.plain)
                    .allowsHitTesting(row.phase == .counting || row.phase == .waiting)
                    .accessibilityLabel([ScanText.title(of: row), subtitle].filter { !$0.isEmpty }.joined(separator: ", "))
            }
            .task(id: isBusy) {
                showsBusy = false
                guard isBusy, (try? await Task.sleep(for: .milliseconds(600))) != nil else { return }
                showsBusy = true
            }
            trailing
        }
    }

    /// After the text, which would jump otherwise, and not for the usual short moment.
    @ViewBuilder private var busy: some View {
        if showsBusy { ProgressView().controlSize(.mini) }
    }

    @ViewBuilder private var trailing: some View {
        switch row.phase {
        case .counting:
            CountStepper(
                count: row.target.count,
                label: .scanCountLabel(
                    product: [ScanText.title(of: row), ScanText.weight(of: row)].compactMap(\.self).joined(separator: ", ")),
                canAdd: row.canAddMore,
                canTakeAway: row.canTakeAway, fill: isOpen ? Theme.background : Theme.fill,
                lastIcon: row.direction == .takeOut ? "arrow.uturn.backward" : "trash"
            ) { session.changeCount(of: row, by: $0) }
        case .waiting:
            CountStepper(
                count: row.waitingCount, label: .scanCountLabel(product: ScanText.title(of: row)),
                fill: isOpen ? Theme.background : Theme.fill, lastIcon: "trash"
            ) { session.changeCount(of: row, by: $0) }
        case .lookingUp, .choosingLot:
            EmptyView()
        case .failed, .asking, .notInStock, .shopInternal, .sorted, .deleted, .whichLine, .fromReceipt, .forLine:
            Button(.scanRemoveFromList, systemImage: "xmark") { session.remove(row) }
                .labelStyle(.iconOnly)
                .font(.footnote.weight(.bold))
                .foregroundStyle(Theme.secondary)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
                .buttonStyle(.plain)
        }
    }

    private var sortButton: some View {
        Button(.scanFillIn, action: onSort)
            .buttonStyle(PillStyle(kind: .attention))
            .fixedSize()
            .disabled(row.failure != nil)
    }

    /// Below what it is part of, which ``PartOfLabel`` says.
    private var subtitle: String {
        switch row.phase {
        case .lookingUp: return String(localized: .scanLookingUp)
        case .failed: return String(localized: .scanNotStored)
        case .waiting:
            var parts = [String(localized: row.direction == .takeOut ? .scanWaitingTakeOut : .scanWaitingPutIn)]
            if row.scannedItems != row.waitingCount { parts.append(String(localized: .scanItems(count: row.scannedItems))) }
            if let weight = row.readWeight { parts.append(StockText.weight(weight)) }
            return parts.joined(separator: ", ")
        case .asking:
            var parts = row.isUnknown ? [String(localized: .scanNewProduct)] : []
            if row.scannedItems > 1 { parts.append(String(localized: .scanItems(count: row.scannedItems))) }
            return (parts + ScanText.read(for: row)).joined(separator: ", ")
        case .deleted: return String(localized: .scanDeleted)
        case .choosingLot: return String(localized: .lotWhich)
        case .notInStock: return String(localized: .scanNotInStockHint)
        case .whichLine: return String(localized: .scanWhichLine)
        case .fromReceipt: return String(localized: .scanFromReceipt(count: row.receiptCount ?? 0))
        case .forLine: return String(localized: .scanForLine(line: row.newLine?.text ?? ""))
        case .shopInternal:
            return ([String(localized: .scanShopOnly)] + ScanText.read(for: row)).joined(separator: ", ")
        case let .sorted(parent):
            if parent.isEmpty { return String(localized: .scanRemoved) }
            return [String(localized: row.parent == nil ? .scanAddedTo(parent: parent) : .scanAdded), ScanText.weight(of: row)]
                .compactMap(\.self).joined(separator: ", ")
        case .counting: break
        }
        guard row.product != nil else {
            return String(localized: row.target.count == 0 ? .scanNewGone : .scanNewWaiting)
        }
        var parts: [String] = []
        if row.direction == .takeOut { parts.append(String(localized: .scanTakenOut)) }
        if row.receiptMark != nil { parts.append(String(localized: .scanTickedOff)) }
        if let total = row.expectedTotal {
            parts.append(String(localized: parts.isEmpty ? .scanNowFirst(count: total) : .scanNow(count: total)))
        }
        if !isOpen || row.direction == .takeOut {
            let place = row.target.place ?? row.lot.map { .init($0) }
            if let name = session.name(ofLocation: place?.locationId) { parts.append(name) }
            if let weight = ScanText.weight(of: row) { parts.append(weight) }
            if let date = place?.expiresOn { parts.append(ScanText.date(date)) }
        }
        return parts.joined(separator: ", ")
    }

    private var isBusy: Bool {
        row.phase == .lookingUp || (row.phase == .counting && row.status == .sending)
    }

    private var isMissing: Bool {
        switch row.phase {
        case .failed, .notInStock, .deleted: true
        case .counting: row.failure != nil || row.target.count == 0
        default: false
        }
    }

    // MARK: Below the name

    @ViewBuilder private var question: some View {
        switch row.phase {
        case .asking:
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
            layout {
                Button(.stockPutIn, systemImage: "plus") { session.choose(.putIn, for: row) }
                    .buttonStyle(PillStyle(kind: .tint, height: 56, isWide: true))
                Button(.stockTakeOut, systemImage: "minus") { session.choose(.takeOut, for: row) }
                    .buttonStyle(PillStyle(kind: isOpen ? .raised : .quiet, height: 56, isWide: true))
            }
        case .whichLine:
            lineQuestion
        case .fromReceipt:
            Button(.scanOneMore, systemImage: "plus") { session.countBesidesReceipt(row) }
                .buttonStyle(PillStyle(kind: isOpen ? .raised : .quiet))
        case .shopInternal where row.mode != .takeOut:
            Button(.scanAddByHand, systemImage: "square.and.pencil", action: onSort).buttonStyle(PillStyle(kind: .attention))
        case .shopInternal:
            Text(.scanShopOnlyHint).font(.subheadline).foregroundStyle(Theme.secondary)
        default:
            EmptyView()
        }
    }

    /// The open lines of the receipt, and "Not on the receipt". Each answer is one tap.
    @ViewBuilder private var lineQuestion: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(session.receipt?.openLines ?? []) { line in
                Button { session.choose(line, for: row) } label: {
                    Text(line.text).font(.subheadline.monospaced()).multilineTextAlignment(.leading)
                }
                .buttonStyle(PillStyle(kind: .attention))
            }
            Button(.scanNotOnReceipt) { session.countBesidesReceipt(row) }
                .buttonStyle(PillStyle(kind: isOpen ? .raised : .quiet))
        }
    }

    private var failure: ScanRow.Status {
        if case let .failed(message) = row.phase { return .failed(message) }
        return row.phase == .counting ? row.status : .stored
    }

    private func failed(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label {
                Text(failedText(message))
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Theme.attention)
            HStack(spacing: 8) {
                Button(.scanSendAgain, systemImage: "arrow.clockwise") { session.sendAgain(row) }
                    .buttonStyle(PillStyle(kind: .attention))
                if row.phase == .counting, row.canBeRemoved {
                    Button(.scanGiveUp) { session.remove(row) }.buttonStyle(PillStyle(kind: isOpen ? .raised : .quiet))
                }
            }
        }
    }

    private func failedText(_ reason: String) -> LocalizedStringResource {
        guard row.phase == .counting else { return .scanNotStoredReason(reason: reason) }
        if row.direction == .takeOut { return .scanNotTakenOutReason(reason: reason) }
        if row.storedCount == 0 { return .scanNotStoredReason(reason: reason) }
        return .scanPartlyStoredReason(stored: row.storedCount, count: row.target.count, reason: reason)
    }

    /// Location, date and weight, or what an unknown product needs.
    @ViewBuilder private var details: some View {
        if row.phase == .waiting {
            if row.direction == .putIn, isOpen || row.readDate != nil || row.wantsExpiry { expiryButton(row.readDate) }
        } else if row.isUnknown {
            if row.target.count > 0 {
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: 8))
                layout {
                    sortButton
                    if isOpen || row.expiresOn != nil { expiryButton(row.expiresOn) }
                }
            }
        } else if let place = row.target.place, row.target.count > 0, isOpen || row.wantsExpiry || row.wantsWeight {
            ChipLayout {
                locationMenu(place)
                if isOpen || row.wantsExpiry { choices { expiryChoices(place) } }
                if row.wantsWeight || isOpen && (row.canBeWeighed || place.weight != nil) { choices { weightChoices(place) } }
            }
        }
    }

    /// They stay together, also where they go to the next line.
    private func choices(@ViewBuilder _ content: () -> some View) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: 8))
        return layout(content)
    }

    @ViewBuilder private func locationMenu(_ place: ScanRow.Place) -> some View {
        if isOpen {
            Menu {
                Picker(.fieldLocation, selection: location(place)) {
                    ForEach(session.locations) { Text($0.name).tag($0.id) }
                }
            } label: {
                chip(session.name(ofLocation: place.locationId) ?? String(localized: .fieldLocation))
            }
            .accessibilityLabel(.fieldLocation)
            .accessibilityValue(session.name(ofLocation: place.locationId) ?? "")
        }
    }

    @ViewBuilder private func expiryChoices(_ place: ScanRow.Place) -> some View {
        expiryButton(place.expiresOn)
        if row.wantsExpiry {
            Button { session.setExpiry(of: row, to: nil) } label: { chip(String(localized: .lotNoDate)) }.buttonStyle(.plain)
        }
    }

    private func expiryButton(_ date: LocalDate?) -> some View {
        Button(action: onExpiry) {
            chip(date.map(ScanText.date) ?? String(localized: .scanAddDate), isPrompt: row.wantsExpiry)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(.fieldExpiryDate)
        .accessibilityValue(date.map(ScanText.date) ?? String(localized: .fieldExpiryDateNone))
    }

    @ViewBuilder private func weightChoices(_ place: ScanRow.Place) -> some View {
        let weight = ScanText.weight(of: row)
        Button(action: onWeight) {
            chip(weight ?? String(localized: .scanAddWeight), isPrompt: row.wantsWeight)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(.fieldWeight)
        .accessibilityValue(weight ?? String(localized: .lotNotWeighed))
        if row.wantsWeight {
            Button { session.setWeight(of: row, to: nil) } label: { chip(String(localized: .scanNoWeight)) }.buttonStyle(.plain)
        }
    }

    private func location(_ place: ScanRow.Place) -> Binding<UUID> {
        Binding { place.locationId } set: { new in
            var changed = place
            changed.locationId = new
            session.setPlace(of: row, to: changed)
        }
    }

    private func chip(_ text: String, isPrompt: Bool = false) -> some View {
        Text(text)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(isPrompt ? Theme.onTag : Theme.ink)
            .padding(.horizontal, 11)
            .frame(minHeight: 30)
            .background(isPrompt ? Theme.tag : Theme.background, in: .capsule)
            .overlay { if !isPrompt { Capsule().strokeBorder(Theme.hairline) } }
            .padding(.vertical, 7)
            .contentShape(.rect)
    }
}

/// From left to right, and on to the next line where there is no room.
private struct ChipLayout: Layout {
    private let spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = frames(of: subviews, in: proposal.width ?? .infinity)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(of: subviews, in: bounds.width)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: .init(frame.size))
        }
    }

    private func frames(of subviews: Subviews, in width: CGFloat) -> [CGRect] {
        var corner = CGPoint.zero, lineHeight: CGFloat = 0
        return subviews.map { subview in
            var size = subview.sizeThatFits(.unspecified)
            if size.width > width { size = subview.sizeThatFits(.init(width: width, height: nil)) }
            // With some tolerance, as the width may be the sum of the same numbers.
            if corner.x > 0, corner.x + size.width > width + 0.5 {
                corner = CGPoint(x: 0, y: corner.y + lineHeight)
                lineHeight = 0
            }
            defer {
                corner.x += size.width + spacing
                lineHeight = max(lineHeight, size.height)
            }
            return CGRect(origin: corner, size: size)
        }
    }
}

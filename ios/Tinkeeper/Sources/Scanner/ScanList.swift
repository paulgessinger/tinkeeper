import SwiftUI

/// The white panel below the camera.
struct ScanList: View {
    let session: ScanSession
    let isFinishing: Bool
    let onExpiry: (ScanRow) -> Void
    let onSort: (ScanRow) -> Void
    let onParent: (ParentRef) -> Void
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
        let failure: String?
        let notice: String?

        init(_ row: ScanRow, isOpen: Bool) {
            id = row.id
            self.isOpen = isOpen
            phase = row.phase
            isEmpty = row.target.count == 0
            hasDate = row.expiresOn != nil
            wantsExpiry = row.wantsExpiry
            failure = row.failure
            notice = row.notice
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if session.rows.isEmpty {
                ContentUnavailableView(
                    "Nothing scanned yet", systemImage: "barcode.viewfinder", description: Text(session.mode.hint + "."))
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(session.rows) { row in
                            ScanRowView(
                                row: row, session: session, isOpen: row.id == openRow,
                                onExpiry: { onExpiry(row) }, onSort: { onSort(row) }, onParent: onParent,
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

    private func discardTitle(_ row: ScanRow) -> String {
        if putsBack(row) { return "Put back" }
        return row.phase == .counting && row.target.count > 0 ? "Discard" : "Remove"
    }

    private func discardIcon(_ row: ScanRow) -> String { putsBack(row) ? "arrow.uturn.backward" : "trash" }

    private var header: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Text(session.itemCount == 1 ? "1 item scanned" : "\(session.itemCount) items scanned")
                .font(.title3.bold())
                .foregroundStyle(Theme.ink)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 8) {
                Button("Undo", systemImage: "arrow.uturn.backward") { session.undoLast() }
                    .buttonStyle(PillStyle())
                    .disabled(!session.canUndo)
                    .accessibilityHint("Takes back the last change")
                Button(action: onDone) {
                    Text("Done").opacity(isFinishing ? 0 : 1).overlay { if isFinishing { ProgressView().tint(Theme.onTint) } }
                }
                .buttonStyle(PillStyle(kind: .tint))
                .disabled(isFinishing)
            }
            .fixedSize()
        }
        .padding(.leading, 20)
        .padding(.trailing, 16)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }
}

private struct ScanRowView: View {
    let row: ScanRow
    let session: ScanSession
    let isOpen: Bool
    let onExpiry: () -> Void
    let onSort: () -> Void
    let onParent: (ParentRef) -> Void
    let onOpen: () -> Void
    @State private var showsBusy = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            PackageView(shape: row.info?.shape ?? .other, productId: row.product?.id ?? row.sortedProductId ?? row.id, isMissing: isMissing)
                .frame(width: 40, height: 44, alignment: .bottom)
            VStack(alignment: .leading, spacing: 8) {
                summary
                question
                if case let .failed(message) = failure { failed(message) }
                if let notice = row.notice {
                    Label(notice, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(Theme.attention)
                }
                if row.phase == .counting { details }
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
                        .accessibilityHint("Opens the parent product")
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
                    .allowsHitTesting(row.phase == .counting)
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
                count: row.target.count, label: "Count of \(ScanText.title(of: row))", canAdd: row.canAddMore,
                canTakeAway: row.canTakeAway, fill: isOpen ? Theme.background : Theme.fill,
                lastIcon: row.direction == .takeOut ? "arrow.uturn.backward" : "trash"
            ) { session.changeCount(of: row, by: $0) }
        case .lookingUp, .choosingLot:
            EmptyView()
        case .failed, .asking, .notInStock, .shopInternal, .sorted:
            Button("Remove from list", systemImage: "xmark") { session.remove(row) }
                .labelStyle(.iconOnly)
                .font(.footnote.weight(.bold))
                .foregroundStyle(Theme.secondary)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
                .buttonStyle(.plain)
        }
    }

    private var sortButton: some View {
        Button("Choose parent", action: onSort)
            .buttonStyle(PillStyle(kind: .attention))
            .fixedSize()
            .disabled(row.failure != nil)
    }

    /// Below what it is part of, which ``PartOfLabel`` says.
    private var subtitle: String {
        switch row.phase {
        case .lookingUp: return "Looking it up"
        case .failed: return "Not stored"
        case .asking:
            var parts = row.product == nil ? ["New product"] : []
            if row.scannedItems > 1 { parts.append("\(row.scannedItems) items") }
            if let date = row.readDate { parts.append(ScanText.date(date)) }
            return parts.joined(separator: ", ")
        case .choosingLot: return "Which one?"
        case .notInStock: return "Not in stock, nothing was changed"
        case .shopInternal:
            return ["This barcode only works in the shop", row.readDate.map(ScanText.date)].compactMap(\.self).joined(separator: ", ")
        case let .sorted(parent):
            if parent.isEmpty { return "Removed" }
            return row.parent == nil ? "Added to \(parent)" : "Added"
        case .counting: break
        }
        guard row.product != nil else {
            if row.target.count == 0 { return "New, not waiting any more" }
            return "New, no parent product yet"
        }
        var parts: [String] = []
        if row.direction == .takeOut { parts.append("Taken out") }
        if let total = row.expectedTotal { parts.append(parts.isEmpty ? "Now \(total) in total" : "now \(total) in total") }
        if !isOpen || row.direction == .takeOut {
            let place = row.target.place ?? row.lot.map { .init(locationId: $0.locationId, expiresOn: $0.expiresOn) }
            if let name = session.name(ofLocation: place?.locationId) { parts.append(name) }
            if let date = place?.expiresOn { parts.append(ScanText.date(date)) }
        }
        return parts.joined(separator: ", ")
    }

    private var isBusy: Bool {
        row.phase == .lookingUp || (row.phase == .counting && row.status == .sending)
    }

    private var isMissing: Bool {
        switch row.phase {
        case .failed, .notInStock: true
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
                Button("Put in", systemImage: "plus") { session.choose(.putIn, for: row) }
                    .buttonStyle(PillStyle(kind: .tint, height: 56, isWide: true))
                Button("Take out", systemImage: "minus") { session.choose(.takeOut, for: row) }
                    .buttonStyle(PillStyle(kind: isOpen ? .raised : .quiet, height: 56, isWide: true))
            }
        case .shopInternal where row.mode != .takeOut:
            Button("Add by hand", systemImage: "square.and.pencil", action: onSort).buttonStyle(PillStyle(kind: .attention))
        case .shopInternal:
            Text("Take it out from the page of its parent product.").font(.subheadline).foregroundStyle(Theme.secondary)
        default:
            EmptyView()
        }
    }

    private var failure: ScanRow.Status {
        if case let .failed(message) = row.phase { return .failed(message) }
        return row.phase == .counting ? row.status : .stored
    }

    private func failed(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label {
                Text("\(failedHeadline) \(message)")
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Theme.attention)
            HStack(spacing: 8) {
                Button("Send again", systemImage: "arrow.clockwise") { session.sendAgain(row) }
                    .buttonStyle(PillStyle(kind: .attention))
                if row.phase == .counting, row.canBeRemoved {
                    Button("Give up") { session.remove(row) }.buttonStyle(PillStyle(kind: isOpen ? .raised : .quiet))
                }
            }
        }
    }

    private var failedHeadline: String {
        guard row.phase == .counting else { return "Not stored." }
        if row.direction == .takeOut { return "Not taken out." }
        if row.storedCount == 0 { return "Not stored." }
        return "Only \(row.storedCount) of \(row.target.count) stored."
    }

    /// Location and date, or what an unknown product needs.
    @ViewBuilder private var details: some View {
        if row.isUnknown {
            if row.target.count > 0 {
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: 8))
                layout {
                    sortButton
                    if isOpen || row.expiresOn != nil { expiryButton(row.expiresOn) }
                }
            }
        } else if let place = row.target.place, row.target.count > 0, isOpen || row.wantsExpiry {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: 8))
            layout {
                if isOpen {
                    Menu {
                        Picker("Location", selection: location(place)) {
                            ForEach(session.locations) { Text($0.name).tag($0.id) }
                        }
                    } label: {
                        chip(session.name(ofLocation: place.locationId) ?? "Location")
                    }
                    .accessibilityLabel("Location")
                    .accessibilityValue(session.name(ofLocation: place.locationId) ?? "")
                }
                expiryButton(place.expiresOn)
                if row.wantsExpiry {
                    Button { session.setExpiry(of: row, to: nil) } label: { chip("No date") }.buttonStyle(.plain)
                }
            }
        }
    }

    private func expiryButton(_ date: LocalDate?) -> some View {
        Button(action: onExpiry) {
            chip(date.map(ScanText.date) ?? "Add expiry date", isPrompt: row.wantsExpiry)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Expiry date")
        .accessibilityValue(date.map(ScanText.date) ?? "None")
    }

    private func location(_ place: ScanRow.Place) -> Binding<UUID> {
        Binding { place.locationId } set: { new in
            session.setPlace(of: row, to: .init(locationId: new, expiresOn: place.expiresOn))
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

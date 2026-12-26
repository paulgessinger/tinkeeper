import SwiftUI

/// The lines to look at, one after the other, as a sheet over the list.
struct ReceiptLines: View {
    let model: ReceiptModel
    let lines: [UUID]
    let close: () -> Void
    @State private var index = 0
    @State private var isDone = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            Group {
                if index < lines.count, let line = model.line(lines[index]) {
                    ReceiptLineView(model: model, line: line, isDone: $isDone, next: next)
                        .id(line.id)
                        .transition(reduceMotion ? .opacity : .push(from: .trailing))
                }
            }
            .animation(reduceMotion ? nil : .snappy, value: index)
            .background(Theme.background)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonClose, systemImage: "xmark", action: close)
                }
                ToolbarItem(placement: .principal) {
                    Text(lines.count > 1 ? .receiptPosition(index: index + 1, count: lines.count) : .receiptOneToLookAt)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                }
                ToolbarItem(placement: .primaryAction) {
                    // Leaves the line open, see "Receipts" in the design.
                    Button(.receiptLater, action: next).tint(Theme.tint).disabled(isDone || model.isSending)
                }
            }
        }
    }

    private func next() {
        // It was about the line that is left.
        model.problem = nil
        if index + 1 < lines.count {
            isDone = false
            index += 1
        } else {
            close()
        }
    }
}

/// Screen 8: one line, what it might be, and how many.
private struct ReceiptLineView: View {
    let model: ReceiptModel
    let line: ReceiptLineDetail
    @Binding var isDone: Bool
    let next: () -> Void

    /// The server's, with a scanned barcode in front.
    @State private var candidates: [ReceiptCandidate]
    /// What is put in if nothing else is chosen.
    @State private var chosen: Int?
    /// Of a product that is new for the household. Suggested as when sorting out a scan.
    @State private var parent: ParentRef?
    /// Named in the picker, and only created when the line is put in, with its location as the default.
    @State private var newParent: ParentRef?
    @State private var count: Int
    @State private var location: UUID?
    @State private var isScanning = false
    @State private var adding = false
    @State private var position = ScrollPosition()
    @State private var choosesParent = false
    @State private var checkedParent: (id: UUID, summary: ParentSummary)?
    @State private var parentToRename: ParentSummary?
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    init(model: ReceiptModel, line: ReceiptLineDetail, isDone: Binding<Bool>, next: @escaping () -> Void) {
        self.model = model
        self.line = line
        _isDone = isDone
        self.next = next
        _candidates = State(initialValue: line.candidates)
        _chosen = State(initialValue: line.candidates.isEmpty ? nil : 0)
        _parent = State(initialValue: line.candidates.first?.found?.suggestedParent)
        _count = State(initialValue: model.count(of: line))
        _location = State(initialValue: line.candidates.first?.product.flatMap(model.location(for:)) ?? model.locations.first?.id)
    }

    private var currency: Currency { model.detail?.currency ?? .euro }
    private var candidate: ReceiptCandidate? { chosen.flatMap { candidates.indices.contains($0) ? candidates[$0] : nil } }

    private var canPutIn: Bool {
        guard let candidate, location != nil, !model.isSending, !isDone else { return false }
        return candidate.product != nil || parent != nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                paper
                question.padding(.top, 18)
                candidateList.padding(.top, 10)
                searchField.padding(.top, 14)
                if candidate?.found != nil { parentRow.padding(.top, 22) }
                countRow.padding(.top, 22)
                locationChips.padding(.top, 18)
                if typeSize.isAccessibilitySize {
                    // At these sizes the buttons would cover most of the page.
                    VStack(spacing: 8) { scanButton; notFoodButton }.padding(.top, 22)
                }
                if let problem = model.problem {
                    Text(problem).font(.subheadline).foregroundStyle(Theme.attention).padding(.top, 12)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
        .scrollPosition($position)
        .safeAreaInset(edge: .bottom, spacing: 0) { buttons }
        .sheet(isPresented: $isScanning) {
            ReceiptScanSheet { code in
                isScanning = false
                Task { await scanned(code) }
            }
        }
        .sheet(isPresented: $adding) {
            // The form for adding without a barcode, filled in from the line. Its "add" marks the line.
            AddSheet(
                api: model.api, start: .search, count: count, weight: line.grams,
                query: ReceiptText.name(of: line.text), receipt: model.mark(of: line), locations: model.locations,
                onAdded: { _ in
                    isDone = true
                    Task {
                        await model.reload()
                        next()
                    }
                })
        }
        .sheet(isPresented: $choosesParent) {
            ParentPicker(chosenId: parent?.id, search: model.api.parents(matching:), newName: newParentName) {
                parent = ParentRef(id: $0.id, name: $0.name)
            } create: { name in
                let named = ParentRef(id: UUID(), name: name)
                (parent, newParent) = (named, named)
            }
        }
        .sheet(item: $parentToRename, onDismiss: next) { parent in
            RenameParentSheet(api: model.api, parent: parent) { _ in
                Task { await model.reload() }
            }
        }
        .onChange(of: model.problem) { _, problem in
            guard let problem else { return }
            // It is at the end of the page, where the buttons may cover it.
            withAnimation(reduceMotion ? nil : .default) { position.scrollTo(edge: .bottom) }
            AccessibilityNotification.Announcement(problem).post()
        }
    }

    // MARK: Parts

    /// The line as it was printed, with its deposit, so that the count can be checked.
    private var paper: some View {
        VStack(alignment: .leading, spacing: 4) {
            printed(line.text, ReceiptText.money(line.amount, currency), isMain: true)
            if let grams = line.grams, let unit = line.unitPrice {
                printed(String(localized: .receiptWeighed(
                    weight: (Double(grams) / 1000).formatted(.number.precision(.fractionLength(3))),
                    price: ReceiptText.money(unit, currency))), nil, isMain: false)
            }
            if let deposit = model.depositText(of: line) {
                printed(String(localized: .receiptDeposit), deposit, isMain: false)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.paper, in: .rect(cornerRadius: 6))
        .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
        .padding(.top, 8)
        .accessibilityElement(children: .combine)
    }

    /// Text and amount side by side, or the amount below where the text needs the width.
    private func printed(_ text: String, _ amount: String?, isMain: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                Text(text)
                Spacer()
                if let amount { Text(amount) }
            }
            VStack(alignment: .leading) {
                Text(text)
                if let amount { Text(amount).frame(maxWidth: .infinity, alignment: .trailing) }
            }
        }
        .font(.body.monospaced())
        .foregroundStyle(isMain ? Theme.ink : Theme.secondary)
    }

    @ViewBuilder private var question: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let level = line.level, !isScanned { LevelBadge(level: level) }
                Text(questionText).font(.subheadline).foregroundStyle(Theme.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                if let level = line.level, !isScanned { LevelBadge(level: level) }
                Text(questionText).font(.subheadline).foregroundStyle(Theme.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// Scanned for this line in "Scan the packages", which says nothing about having put it in before.
    private var isScanned: Bool { model.scannedNew[line.id] != nil }

    /// A barcode nothing is known about is named after the line, which says more than its digits.
    private func title(of candidate: ReceiptCandidate) -> String {
        if candidate.found?.info == ProductInfo() { return ReceiptText.name(of: line.text) }
        return ReceiptText.title(of: candidate) ?? ""
    }

    private var questionText: LocalizedStringResource {
        if isScanned { return .receiptAskScanned }
        return switch line.level {
        case .sure: .receiptAskSure
        case .likely: .receiptAskLikely
        case .guess: line.candidates.count > 1 ? .receiptAskGuess(count: line.candidates.count) : .receiptAskLikely
        case .unknown, nil: .receiptAskUnknown
        }
    }

    private var candidateList: some View {
        VStack(spacing: 0) {
            ForEach(Array(candidates.enumerated()), id: \.offset) { index, candidate in
                Button { choose(index) } label: {
                    candidateRow(candidate, isChosen: chosen == index)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(chosen == index ? .isSelected : [])
                Divider().overlay(Theme.hairline)
            }
        }
        .padding(.horizontal, -20)
    }

    /// Named after the product until something is typed, as when editing a product. Never without a name.
    private func newParentName(_ query: String) -> String? {
        let known = candidate?.found?.info.name?.trimmed ?? ""
        return [query, known, ReceiptText.name(of: line.text)].first { !$0.isEmpty }
    }

    private func choose(_ index: Int) {
        chosen = index
        // What was refused was about another product.
        model.problem = nil
        let candidate = candidates[index]
        if let product = candidate.product, let location = model.location(for: product) { self.location = location }
        parent = candidate.found?.suggestedParent
    }

    private func candidateRow(_ candidate: ReceiptCandidate, isChosen: Bool) -> some View {
        HStack(spacing: 14) {
            ReceiptPackage(candidate: candidate, lineId: line.id).frame(width: 30, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(title(of: candidate)).font(.body.weight(.semibold)).foregroundStyle(Theme.ink)
                Text(source(of: candidate)).font(.subheadline).foregroundStyle(Theme.secondary)
            }
            Spacer(minLength: 0)
            Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 26))
                .foregroundStyle(isChosen ? Theme.tint : Theme.shelf)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(isChosen ? Theme.fill : .clear)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    private func source(of candidate: ReceiptCandidate) -> String {
        if let product = candidate.product {
            return String(localized: .receiptYours(parent: product.parent.name, count: product.count))
        }
        if candidate.found?.info == ProductInfo() { return String(localized: .receiptScannedNew) }
        return String(localized: candidate.isWithoutBarcode ? .receiptWithoutBarcode : .receiptFromOpenFoodFacts)
    }

    /// Where a new product belongs, suggested as when sorting out a scan.
    private var parentRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            ParentProductLabel(title: parent != nil && parent == candidate?.found?.suggestedParent
                ? .sortSuggestedParent : .parentProduct)
            if let parent {
                Button { choosesParent = true } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(parent.name).font(.body.weight(.semibold)).foregroundStyle(Theme.ink)
                                .multilineTextAlignment(.leading)
                            if parent == newParent {
                                Text(.productParentNew).font(.subheadline).foregroundStyle(Theme.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                        Text(.receiptChangeParent).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.tint)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .frame(minHeight: 52)
                    .background(Theme.fill, in: .rect(cornerRadius: 14))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint(.productParentHint)
            } else {
                Button(.sortChooseParent, systemImage: "magnifyingglass") { choosesParent = true }
                    .buttonStyle(PillStyle(kind: .attention, height: 44))
            }
        }
    }

    /// Leads to adding without a barcode, with the line in the search.
    private var searchField: some View {
        Button { adding = true } label: {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondary).accessibilityHidden(true)
                Text(ReceiptText.query(of: line.text)).foregroundStyle(Theme.ink)
                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 48)
            .background(Theme.fill, in: .capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(.receiptSearch)
        .accessibilityValue(ReceiptText.query(of: line.text))
    }

    private var countRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) { stepper; countNotes }
            VStack(alignment: .leading, spacing: 8) { stepper; countNotes }
        }
    }

    private var stepper: some View {
        CountStepper(count: count, minimum: 1) { count += $0 }.fixedSize()
    }

    private var countNotes: some View {
        VStack(alignment: .leading, spacing: 2) {
            if line.countFromDeposit, let deposit = model.depositText(of: line) {
                Text(.receiptCountFromDeposit(count: line.count, deposit: deposit))
            }
            if count > 1 {
                Text(.receiptEach(price: ReceiptText.money(ReceiptText.each(line.amount, count: count), currency)))
            }
        }
        .font(.subheadline)
        .foregroundStyle(Theme.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var locationChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(model.locations) { place in
                    FilterChip(title: place.name, isOn: location == place.id) { location = place.id }
                }
            }
        }
        // They scroll to the edges of the screen, and start in line with the rest.
        .contentMargins(.horizontal, 20, for: .scrollContent)
        .padding(.horizontal, -20)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(.fieldLocation)
    }

    private var buttons: some View {
        // The page scrolls behind it, so only the buttons have a background, which hides it while they are translucent.
        VStack(spacing: 8) {
            if !typeSize.isAccessibilitySize {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { scanButton; notFoodButton }
                    VStack(spacing: 8) { scanButton; notFoodButton }
                }
            }
            Button(candidate?.isWithoutBarcode == true
                ? .receiptPutInWithoutBarcode(count: count) : .receiptPutInCount(count: count)) { Task { await putIn() } }
                .buttonStyle(PillStyle(kind: .tint, height: 56, isWide: true))
                .disabled(!canPutIn)
                .background(Theme.background, in: .capsule)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        }
        .disabled(model.isSending || isDone)
        .padding(.horizontal, 20)
        .padding(.bottom, 4)
        .padding(.top, 8)
    }

    private var scanButton: some View {
        Button { isScanning = true } label: {
            Label(.receiptScanPackage, systemImage: "barcode.viewfinder")
        }
        .buttonStyle(PillStyle(height: 50, isWide: true))
        .disabled(model.isSending || isDone)
        .background(Theme.background, in: .capsule)
    }

    private var notFoodButton: some View {
        Button(.receiptNotFood) {
            Task {
                if await model.setNotFood(true, line) {
                    isDone = true
                    next()
                }
            }
        }
        .buttonStyle(PillStyle(height: 50, isWide: true))
        .fixedSize(horizontal: true, vertical: false)
        .disabled(model.isSending || isDone)
        .background(Theme.background, in: .capsule)
    }

    // MARK: Actions

    private func putIn() async {
        guard !isDone, let candidate, let location else { return }
        var succeeded = false
        var joined: ParentSummary?
        if let product = candidate.product {
            succeeded = await model.putIn(line, product: product, location: location, count: count)
        } else if let found = candidate.found, let parent {
            let isNew = parent == newParent
            if isNew {
                if await !model.createParent(parent, for: found.info, at: location) { return }
            }
            if let checked = checkedParent, checked.id == parent.id {
                joined = checked.summary
            } else {
                joined = await ReceiptModel.parentToRename(parentId: parent.id, isNewParent: isNew, api: model.api)
                checkedParent = joined.map { (parent.id, $0) }
            }
            succeeded = await model.putIn(line, new: found, in: parent.id, location: location, count: count)
        }
        if succeeded {
            isDone = true
            app.stockChanged()
            if let joined {
                parentToRename = joined
            } else {
                next()
            }
        }
    }

    /// Settles the line for certain: a product of the household is put in, a new one becomes the choice.
    private func scanned(_ code: String) async {
        guard !isDone else { return }
        model.problem = nil
        do {
            let lookup = try await model.api.lookUp(code)
            switch lookup.status {
            case .known:
                guard let product = lookup.product, let location = model.location(for: product) ?? location else { return }
                if await model.putIn(line, product: product, location: location, count: count) {
                    isDone = true
                    app.stockChanged()
                    next()
                }
            case .found, .notFound, .unavailable:
                let found = FoundProduct(
                    code: lookup.code, info: lookup.info ?? ProductInfo(), suggestedParent: lookup.suggestedParent)
                candidates.removeAll { $0.found?.code == found.code }
                candidates.insert(ReceiptCandidate(found: found), at: 0)
                choose(0)
            case .shopInternal:
                // Only means something in one shop, so it cannot be kept.
                adding = true
            }
        } catch {
            model.problem = error.localizedDescription
        }
    }

}

/// A product's package, guessed from Open Food Facts for one that is new. Dashed where nothing was found.
struct ReceiptPackage: View {
    let candidate: ReceiptCandidate?
    let lineId: UUID

    var body: some View {
        if let product = candidate?.product {
            PackageView(shape: product.info.shape ?? .other, look: product.info.look, productId: product.id)
        } else if let found = candidate?.found {
            PackageView(shape: found.info.shape ?? .other, look: found.info.look, productId: lineId)
        } else {
            PackageView(shape: .other, look: nil, productId: lineId, isMissing: true)
        }
    }
}

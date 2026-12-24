import SwiftUI

/// The lines to look at, one after the other, as a sheet over the list.
struct ReceiptLines: View {
    let model: ReceiptModel
    let lines: [UUID]
    let close: () -> Void
    @State private var index = 0

    var body: some View {
        NavigationStack {
            Group {
                if index < lines.count, let line = model.line(lines[index]) {
                    ReceiptLineView(model: model, line: line, next: next)
                        .id(line.id)
                        .transition(.push(from: .trailing))
                }
            }
            .animation(.snappy, value: index)
            .background(Theme.background)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonClose, systemImage: "xmark", action: close)
                }
                ToolbarItem(placement: .principal) {
                    Text(lines.count > 1 ? .receiptPosition(index: index + 1, count: lines.count) : .receiptOneToLookAt)
                        .font(.headline)
                }
                ToolbarItem(placement: .primaryAction) {
                    // Leaves the line open, see "Receipts" in the design.
                    Button(.receiptLater, action: next).tint(Theme.tint)
                }
            }
        }
    }

    private func next() {
        if index + 1 < lines.count { index += 1 } else { close() }
    }
}

/// Screen 8: one line, what it might be, and how many.
private struct ReceiptLineView: View {
    let model: ReceiptModel
    let line: ReceiptLineDetail
    let next: () -> Void

    /// What is put in if nothing else is chosen.
    @State private var chosen: Int?
    @State private var count: Int
    @State private var location: UUID?
    @State private var isScanning = false
    @State private var adding = false
    @State private var sorting: Sorting?
    @Environment(AppModel.self) private var app

    private struct Sorting: Identifiable {
        let id = UUID()
        let model: SortingModel
    }

    init(model: ReceiptModel, line: ReceiptLineDetail, next: @escaping () -> Void) {
        self.model = model
        self.line = line
        self.next = next
        _chosen = State(initialValue: line.candidates.isEmpty ? nil : 0)
        _count = State(initialValue: model.count(of: line))
        _location = State(initialValue: line.candidates.first?.product.flatMap(model.location(for:)) ?? model.locations.first?.id)
    }

    private var currency: Currency { model.detail?.currency ?? .euro }
    private var candidate: ReceiptCandidate? { chosen.flatMap { line.candidates.indices.contains($0) ? line.candidates[$0] : nil } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                paper
                question.padding(.top, 18)
                candidates.padding(.top, 10)
                searchField.padding(.top, 14)
                countRow.padding(.top, 22)
                locationChips.padding(.top, 18)
                if let problem = model.problem {
                    Text(problem).font(.subheadline).foregroundStyle(Theme.attention).padding(.top, 12)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { buttons }
        .sheet(isPresented: $isScanning) {
            ReceiptScanSheet { code in
                isScanning = false
                Task { await scanned(code) }
            }
        }
        .sheet(isPresented: $adding) {
            // The form for adding without a barcode, filled in from the line.
            AddSheet(
                api: model.api, start: .search, count: count, weight: line.grams,
                query: ReceiptText.name(of: line.text), locations: model.locations,
                onAdded: { added in
                    model.settled(line, as: StockText.title(of: added.product))
                    next()
                })
        }
        .sheet(item: $sorting) { sorting in
            SortingFlow(model: sorting.model) {
                self.sorting = nil
                if let entry = sorting.model.entries.first, entry.state == .done {
                    model.settled(line, as: entry.product.map(StockText.title(of:)) ?? entry.parentName ?? line.text)
                    app.stockChanged()
                    next()
                }
            }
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
    }

    private func printed(_ text: String, _ amount: String?, isMain: Bool) -> some View {
        HStack {
            Text(text)
            Spacer()
            if let amount { Text(amount) }
        }
        .font(.body.monospaced())
        .foregroundStyle(isMain ? Theme.ink : Theme.secondary)
    }

    @ViewBuilder private var question: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let level = line.level { LevelBadge(level: level) }
            Text(questionText).font(.subheadline).foregroundStyle(Theme.secondary)
        }
    }

    private var questionText: LocalizedStringResource {
        switch line.level {
        case .sure: .receiptAskSure
        case .likely: .receiptAskLikely
        case .guess: line.candidates.count > 1 ? .receiptAskGuess(count: line.candidates.count) : .receiptAskLikely
        case .unknown, nil: .receiptAskUnknown
        }
    }

    private var candidates: some View {
        VStack(spacing: 0) {
            ForEach(Array(line.candidates.enumerated()), id: \.offset) { index, candidate in
                Button {
                    chosen = index
                    if let product = candidate.product, let location = model.location(for: product) { self.location = location }
                } label: {
                    candidateRow(candidate, isChosen: chosen == index)
                }
                .buttonStyle(.plain)
                Divider().overlay(Theme.hairline)
            }
        }
        .padding(.horizontal, -20)
    }

    private func candidateRow(_ candidate: ReceiptCandidate, isChosen: Bool) -> some View {
        HStack(spacing: 14) {
            Group {
                if let product = candidate.product {
                    PackageView(shape: product.info.shape ?? .other, look: product.info.look, productId: product.id)
                } else {
                    PackageView(shape: .other, look: nil, productId: line.id)
                }
            }
            .frame(width: 30, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(ReceiptText.title(of: candidate) ?? "").font(.body.weight(.semibold)).foregroundStyle(Theme.ink)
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
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private func source(of candidate: ReceiptCandidate) -> String {
        guard let product = candidate.product else { return String(localized: .receiptFromOpenFoodFacts) }
        return String(localized: .receiptYours(parent: product.parent.name, count: product.count))
    }

    /// Leads to adding without a barcode, with the line in the search.
    private var searchField: some View {
        Button { adding = true } label: {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondary)
                Text(ReceiptText.query(of: line.text)).foregroundStyle(Theme.ink)
                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 48)
            .background(Theme.fill, in: .capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(.receiptSearch)
    }

    private var countRow: some View {
        HStack(spacing: 14) {
            CountStepper(count: count, minimum: 1) { count += $0 }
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
        }
    }

    private var locationChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(model.locations) { place in
                    FilterChip(title: place.name, isOn: location == place.id) { location = place.id }
                }
            }
        }
    }

    private var buttons: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button { isScanning = true } label: {
                    Label(.receiptScanPackage, systemImage: "barcode.viewfinder")
                }
                .buttonStyle(PillStyle(height: 50, isWide: true))
                Button(.receiptNotFood) {
                    Task { if await model.setNotFood(true, line) { next() } }
                }
                .buttonStyle(PillStyle(height: 50))
            }
            Button(.receiptPutInCount(count: count)) { Task { await putIn() } }
                .buttonStyle(PillStyle(kind: .tint, height: 56, isWide: true))
                .disabled(candidate == nil || location == nil || model.isSending)
        }
        .disabled(model.isSending)
        .padding(.horizontal, 20)
        .padding(.bottom, 4)
        .padding(.top, 8)
        .background(Theme.background.opacity(0.9))
    }

    // MARK: Actions

    private func putIn() async {
        guard let candidate, let location else { return }
        if let product = candidate.product {
            if await model.putIn(line, product: product, location: location, count: count) {
                app.stockChanged()
                next()
            }
        } else if let found = candidate.found {
            // New for the household: sorted out like a scan, which brings the barcode.
            await sortOut(found.code)
        }
    }

    /// Settles the line for certain: a product of the household is put in, a new one is sorted out.
    private func scanned(_ code: String) async {
        do {
            let lookup = try await model.api.lookUp(code)
            if lookup.status == .known, let product = lookup.product {
                let location = model.location(for: product) ?? location
                guard let location else { return }
                if await model.putIn(line, product: product, location: location, count: count) {
                    app.stockChanged()
                    next()
                }
            } else {
                await sortOut(lookup.code)
            }
        } catch {
            model.problem = error.localizedDescription
        }
    }

    private func sortOut(_ code: String) async {
        do {
            let item = try await model.api.addToInbox(InboxCreate(
                id: UUID(), code: code, scans: count, locationId: location, expiresOn: nil))
            sorting = Sorting(model: SortingModel(api: model.api, scanned: [item], locations: model.locations))
        } catch {
            model.problem = error.localizedDescription
        }
    }
}

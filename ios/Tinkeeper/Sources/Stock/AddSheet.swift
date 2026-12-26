import SwiftUI

/// What was put in with an ``AddSheet``.
nonisolated struct AddedItems: Equatable {
    let product: Product
    let count: Int
    /// Of one item, in grams.
    var weight: Int?
}

/// Puts something in without scanning it, see ``AddByHand``.
struct AddSheet: View {
    @State private var model: AddByHand
    /// The lines of a shop's label, and the name found in them.
    private let labelText: [String]
    @State private var nameOnLabel: String?
    /// Typed into the search already.
    private let query: String?
    /// The line of a receipt that this puts in.
    private let receipt: ReceiptMark?
    /// Leads to the scanner, for another product of this parent product. Called before the sheet closes, so whoever
    /// shows it has to wait until it is gone. Nil where that makes no sense.
    private let onScan: ((ParentSummary) -> Void)?
    private let onAdded: (AddedItems) -> Void

    @Environment(AppModel.self) private var app
    @Environment(StockChanges.self) private var changes
    @Environment(\.dismiss) private var dismiss

    init(
        api: any TinkeeperAPI, start: AddByHand.Start, count: Int = 1, expiresOn: LocalDate? = nil, weight: Int? = nil,
        labelText: [String] = [], query: String? = nil, receipt: ReceiptMark? = nil, locations: [Location], onScan: ((ParentSummary) -> Void)? = nil, onAdded: @escaping (AddedItems) -> Void = { _ in }
    ) {
        _model = State(initialValue: AddByHand(
            api: api, start: start, count: count, expiresOn: expiresOn, weight: weight, locations: locations,
            receipt: receipt))
        self.receipt = receipt
        self.labelText = labelText
        self.query = query
        self.onScan = onScan
        self.onAdded = onAdded
    }

    var body: some View {
        NavigationStack(path: $model.path) {
            page(model.root, isRoot: true)
                .navigationDestination(for: AddByHand.Page.self) { page($0, isRoot: false) }
        }
    }

    @ViewBuilder private func page(_ page: AddByHand.Page, isRoot: Bool) -> some View {
        switch page {
        case .search: search
        case .putIn: putIn(isRoot: isRoot)
        case .newProduct: if let form = model.form { newProduct(form, isRoot: isRoot) }
        }
    }

    // MARK: Pages

    private var search: some View {
        ParentSearch(
            hint: .addSearchHint, suggestion: nameOnLabel, initialQuery: query,
            // Otherwise there is something to look at first. Going back from a product leads here as well.
            startsTyping: labelText.isEmpty && query == nil && model.path.isEmpty, search: model.api.parents(matching:), newName: { $0.isEmpty ? nil : $0 },
            newTitle: { .addNewNamed(name: $0) }, offersNewLast: true, choose: model.choose,
            create: model.addNewProduct(named:))
            .task {
                guard nameOnLabel == nil, let name = await LabelName.suggest(from: labelText) else { return }
                withAnimation(Skeleton.fade) { nameOnLabel = name }
            }
            .navigationTitle(.addTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel, systemImage: "xmark") { dismiss() }
                }
            }
    }

    private func putIn(isRoot: Bool) -> some View {
        ZStack {
            if let detail = model.detail {
                AddStockPage(
                    detail: detail, locations: model.locations, count: model.count, expiresOn: model.expiresOn,
                    readWeight: model.weight, receipt: receipt, isPushed: !isRoot,
                    onScan: onScan.map { scan in
                        {
                            scan(detail.parent)
                            dismiss()
                        }
                    },
                    onNewProduct: { model.addNewProduct() }, onSaved: onAdded, close: { dismiss() })
                    .transition(.opacity)
            } else if let problem = model.problem {
                LoadingFailed(message: problem) { await model.loadProducts() }
            } else {
                AddStockSkeleton().transition(.opacity)
            }
        }
        .animation(Skeleton.fade, value: model.detail == nil)
        .navigationTitle(.stockPutIn)
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.loadProducts() }
    }

    private func newProduct(_ form: SortingModel, isRoot: Bool) -> some View {
        let entry = form.entries.first
        let isSaving = entry?.isSaving == true
        // Going back would lose what may have been sent.
        let isStuck = isSaving || entry?.hasStarted == true
        return SortingSteps(model: form) { finish(form) }
            .navigationBarBackButtonHidden(isStuck)
            .toolbar {
                if isRoot || isStuck {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(.commonCancel, systemImage: "xmark") {
                            if isStuck { app.stockChanged() }
                            dismiss()
                        }
                        .disabled(isSaving)
                    }
                }
            }
            // As when sorting out: what was typed should not be lost by accident.
            .interactiveDismissDisabled()
    }

    private func finish(_ form: SortingModel) {
        if let entry = form.entries.first, entry.state == .done, let product = entry.product {
            if let event = entry.event { changes.confirm(event) } else { app.stockChanged() }
            onAdded(AddedItems(product: product, count: entry.itemCount, weight: entry.itemWeight))
        }
        dismiss()
    }
}

/// "New product…", which asks how where there is a choice.
struct NewProductMenu<Title: View>: View {
    let onScan: (() -> Void)?
    let onNewProduct: () -> Void
    @ViewBuilder let title: Title

    var body: some View {
        if let onScan {
            Menu {
                Button(.addByScanning, systemImage: "barcode.viewfinder", action: onScan)
                Button(.addWithoutBarcode, systemImage: "square.and.pencil", action: onNewProduct)
            } label: {
                title
            }
            .buttonStyle(.plain)
        } else {
            Button(action: onNewProduct) { title }.buttonStyle(.plain)
        }
    }
}

/// ``AddStockPage`` before the products have loaded.
private struct AddStockSkeleton: View {
    var body: some View {
        Form {
            Section {
                product(170).accessibilityElement(children: .ignore).accessibilityLabel(.commonLoading)
                product(140).accessibilityHidden(true)
            }
            Section {
                HStack { line(60); Spacer(); line(90) }.skeletonPulse()
                HStack { line(80); Spacer(); line(70) }.skeletonPulse()
            }
            .accessibilityHidden(true)
        }
        .scrollDisabled(true)
    }

    private func product(_ width: CGFloat) -> some View {
        VStack(alignment: .leading) {
            line(width)
            line(60, .subheadline)
        }
        .skeletonPulse()
    }

    /// The usual grey would not show on the rows of a form in the dark.
    private func line(_ width: CGFloat, _ font: Font = .body) -> some View {
        SkeletonLine(width, font, fill: Color(uiColor: .tertiarySystemFill))
    }
}

#if DEBUG
#Preview {
    let model = AppModel(api: ExampleAPI())
    AddSheet(api: ExampleAPI(), start: .search, locations: [])
        .environment(model)
        .environment(StockChanges(api: ExampleAPI(), model: model))
}
#endif

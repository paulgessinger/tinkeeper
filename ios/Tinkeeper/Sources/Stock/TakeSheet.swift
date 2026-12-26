import SwiftUI

/// What has to be asked before something is taken out: which item, how much of it, or both.
nonisolated struct TakeQuestion: Identifiable {
    let id = UUID()
    var removal = Removal.takeOut
    /// With their lots.
    let products: [Product]
    /// The setting of the parent product.
    let asksForAmount: Bool
    /// Nil if it has to be chosen first.
    var lot: Lot?

    enum Start {
        /// There is nothing to ask.
        case take(Lot)
        case ask(TakeQuestion)
        case nothingLeft
    }

    /// `lot` if somebody has chosen it already.
    static func start(_ removal: Removal, of lot: Lot? = nil, in detail: ParentDetail) -> Start {
        let products = detail.products.filter { !$0.lots.isEmpty }
        guard !products.isEmpty else { return .nothingLeft }
        let known = lot ?? LotChooser.onlyChoice(in: products)
        let question = Self(
            removal: removal, products: products, asksForAmount: detail.parent.asksForAmount, lot: known)
        if let known, !question.asksHowMuch(of: known) { return .take(known) }
        return .ask(question)
    }

    func product(of lot: Lot) -> Product? { products.first { $0.id == lot.productId } }

    func asksHowMuch(of lot: Lot) -> Bool {
        asksForAmount && product(of: lot).map { lot.isDivisible(in: $0) } == true
    }
}

/// Asks which item, and then how much of it if its parent product wants that.
struct TakeSheet: View {
    let question: TakeQuestion
    let locations: [Location]
    /// Without an amount, all of it.
    let onTake: (Lot, Part?) -> Void

    @State private var chosen: [Lot] = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack(path: $chosen) {
            Group {
                if let lot = question.lot, question.asksHowMuch(of: lot) { amount(of: lot) } else { chooser }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel, systemImage: "xmark") { dismiss() }
                }
            }
            .navigationDestination(for: Lot.self) { amount(of: $0) }
        }
        .presentationDetents([.medium, .large])
    }

    private var chooser: some View {
        LotChooser(products: question.products, locations: locations) { lot in
            if question.asksHowMuch(of: lot) { chosen = [lot] } else { onTake(lot, nil) }
        }
        .navigationTitle(question.removal == .discard ? .lotDiscardWhich : .lotTakeOutWhich)
        .navigationSubtitle(question.products.first.map { Text(.parentProductsOf(parent: $0.parent.name)) } ?? Text(verbatim: ""))
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private func amount(of lot: Lot) -> some View {
        if let product = question.product(of: lot), let held = lot.held(in: product) {
            TakeAmountPage(removal: question.removal, product: product, lot: lot, held: held) { onTake(lot, $0) }
                .id(held)
        }
    }
}

/// How much of one item is taken out. All of it is always one tap away.
private struct TakeAmountPage: View {
    let removal: Removal
    let product: Product
    let lot: Lot
    let held: Part
    let onTake: (Part?) -> Void
    @State private var draft: PartDraft

    init(removal: Removal, product: Product, lot: Lot, held: Part, onTake: @escaping (Part?) -> Void) {
        self.removal = removal
        self.product = product
        self.lot = lot
        self.held = held
        self.onTake = onTake
        _draft = State(initialValue: PartDraft(of: held, value: held.unit == .pieces ? 1 : nil))
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                heading
                VStack(spacing: 6) {
                    PartField(title: .takeHowMuch, draft: $draft, startsTyping: true)
                        .font(.wide(.largeTitle))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Theme.fill, in: .rect(cornerRadius: 16))
                    // Keeps its height, so that the buttons stay where they are.
                    (hint.map { Text($0) } ?? Text(verbatim: " "))
                        .accessibilityHidden(hint == nil)
                        .font(.subheadline)
                        .foregroundStyle(draft.isInvalid ? Theme.attention : Theme.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                }
                VStack(spacing: 10) {
                    // All of what was full is the whole package, also for the history.
                    Button { if let part = draft.part { onTake(part == held && lot.left == nil ? nil : part) } } label: {
                        Text(title).lineLimit(2).minimumScaleFactor(0.8)
                    }
                    .buttonStyle(PillStyle(kind: .tint, height: 52, isWide: true))
                    .disabled(draft.part == nil)
                    Button { onTake(nil) } label: { Text(all).lineLimit(2).minimumScaleFactor(0.8) }
                        .buttonStyle(PillStyle(height: 52, isWide: true))
                }
            }
            .padding(20)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background)
        .navigationTitle(.takeHowMuch)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var heading: some View {
        let art = PackageArt(shape: product.info.shape ?? .other, look: product.info.look, productId: product.id)
        return HStack(spacing: 12) {
            PackageDrawing(art: art, scale: art.scale(filling: CGSize(width: 44, height: 42))).frame(width: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(StockText.name(of: product)).font(.body.weight(.semibold)).foregroundStyle(Theme.ink)
                Text(StockText.left(of: lot, in: product) ?? String(localized: .takeInIt(amount: StockText.part(held))))
                    .font(.subheadline).foregroundStyle(Theme.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    /// Nil while nothing was typed.
    private var hint: LocalizedStringResource? {
        if let problem = draft.problem { return problem }
        guard let part = draft.part else { return nil }
        return part == held
            ? .takeNothingLeft : .takeLeftThen(left: StockText.part(Part(value: held.value - part.value, unit: held.unit)))
    }

    private var title: LocalizedStringResource {
        guard let part = draft.part else { return removal == .discard ? .stockDiscard : .stockTakeOut }
        let amount = StockText.part(part)
        return removal == .discard ? .discardAmount(amount: amount) : .takeAmount(amount: amount)
    }

    private var all: LocalizedStringResource {
        if lot.left != nil { return removal == .discard ? .discardRest : .takeRest }
        return removal == .discard ? .discardWhole : .takeWhole
    }
}

#if DEBUG
#Preview {
    if let list: ProductList = try? ExampleAPI.load("products"),
       let eggs = list.parents.first(where: { $0.parent.asksForAmount }) {
        TakeSheet(
            question: TakeQuestion(products: eggs.products, asksForAmount: true, lot: eggs.products[0].lots[0]),
            locations: []) { _, _ in }
    }
}
#endif

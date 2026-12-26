import SwiftUI

/// Everything about one parent product: its products, their lots, and changes to them.
struct ParentView: View {
    let api: any TinkeeperAPI
    let route: ParentRoute
    let locations: [Location]
    /// Leads to the scanner, for a new product.
    var onScan: (ParentSummary) -> Void = { _ in }
    var onLeaving: (Bool) -> Void = { _ in }
    /// This parent product is gone, its products are in another one.
    var onMerged: (ParentSummary) -> Void = { _ in }

    private enum Editor: Identifiable {
        case parent(ParentSummary)
        case product(Product)
        case add(ParentDetail)
        case correct(Lot, String)
        case move(Lot, String)
        case expiry(Lot, String)
        case weight(Lot, String)
        case left(Lot, Product, String)
        case merge(ParentSummary)
        case renameParent(ParentSummary)

        var id: String {
            switch self {
            case .parent: "parent"
            case let .product(product): "product \(product.id)"
            case .add: "add"
            case let .correct(lot, _): "correct \(lot.id)"
            case let .move(lot, _): "move \(lot.id)"
            case let .expiry(lot, _): "expiry \(lot.id)"
            case let .weight(lot, _): "weight \(lot.id)"
            case let .left(lot, _, _): "left \(lot.id)"
            case .merge: "merge"
            case let .renameParent(parent): "renameParent \(parent.id)"
            }
        }
    }

    @Environment(AppModel.self) private var model
    @Environment(StockChanges.self) private var changes
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @ScaledMetric(relativeTo: .largeTitle) private var countSize: CGFloat = 64
    @State private var page = PageLoader<ParentDetail>()
    @State private var editor: Editor?
    @State private var question: TakeQuestion?
    @State private var chosen: EventRequest?
    @State private var width: CGFloat = 0
    @State private var isScrolled = false
    @State private var isLeaving = false
    @State private var merged: ParentSummary?
    /// To be opened once the sheet has gone.
    @State private var scansFor: ParentSummary?
    @State private var renameAfterClose: ParentSummary?
    @State private var isSlow = false
    @State private var deletion = DeletionDialog()

    private var name: String { page.value?.parent.name ?? route.name }

    private var isLoading: Bool { page.value == nil && page.problem == nil }

    var body: some View {
        ScrollView {
            if let detail = page.value {
                content(detail)
            }
        }
        .skeleton(isLoading: isLoading) {
            ParentSkeleton(name: name).opacity(page.value == nil && !isLoading ? 0 : 1)
        }
        .scrollDisabled(isLoading)
        .task {
            guard (try? await Task.sleep(for: Skeleton.delay)) != nil, isLoading else { return }
            withAnimation(.easeOut(duration: 0.2)) { isSlow = true }
        }
        .swipeActionsContainer()
        .overlay {
            if page.value == nil, let problem = page.problem {
                LoadingFailed(message: problem) { await load() }
            }
        }
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top > 40 } action: {
            isScrolled = $1
        }
        .background(Theme.background)
        .pullToRefresh { await refresh() }
        .task(id: model.stockRevision) { await load() }
        .onLeaving {
            isLeaving = $0
            onLeaving($0)
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .safeAreaBar(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                ChangeConfirmation()
                if page.value != nil || isLoading {
                    actions(page.value).animation(Skeleton.fade, value: isLoading)
                }
            }
            // The tab bar appears in the same place.
            .opacity(isLeaving ? 0 : 1)
            .animation(reducesMotion ? nil : .default, value: isLeaving)
        }
        .sheet(item: $editor) {
            if let scansFor { onScan(scansFor) }
            scansFor = nil
            if let parent = renameAfterClose {
                renameAfterClose = nil
                editor = .renameParent(parent)
                return
            }
            guard let merged else { return }
            onMerged(merged)
            model.stockChanged()
        } content: { editor in
            switch editor {
            case let .parent(parent): ParentEditor(api: api, parent: parent, locations: locations)
            case let .product(product):
                ProductEditor(api: api, product: product, parent: page.value?.parent) { renameAfterClose = $0 }
            case let .add(detail):
                AddSheet(api: api, start: .parent(detail), locations: locations, onScan: { scansFor = $0 })
            case let .correct(lot, name): CorrectCountSheet(lot: lot, name: name)
            case let .move(lot, name): MoveSheet(lot: lot, name: name, locations: locations)
            case let .expiry(lot, name): LotExpirySheet(lot: lot, name: name)
            case let .weight(lot, name): LotWeightSheet(lot: lot, name: name)
            case let .left(lot, product, name): LotLeftSheet(lot: lot, product: product, name: name)
            case let .merge(parent): MergeSheet(api: api, parent: parent) { merged = $0 }
            case let .renameParent(parent): RenameParentSheet(api: api, parent: parent)
            }
        }
        // Sent only once the sheet has gone, so that an error can be shown.
        .sheet(item: $question) {
            if let chosen { changes.perform(chosen) }
            chosen = nil
        } content: { question in
            TakeSheet(question: question, locations: locations) { lot, amount in
                chosen = question.removal.one(of: lot, amount: amount)
                self.question = nil
            }
        }
        .deletes($deletion)
    }

    private func refresh() async {
        await model.sync()
        await load()
    }

    private func load() async {
        // It closes now, and should not change before it has gone.
        if page.value != nil, changes.deletedParents.contains(route.id) { return }
        await page.load(model) { try await api.parent(route.id) }
    }

    /// Asks which item and how much of it, where that is a question.
    private func take(_ removal: Removal = .takeOut, of lot: Lot? = nil, in detail: ParentDetail) {
        switch TakeQuestion.start(removal, of: lot, in: detail) {
        case let .take(lot): changes.perform(removal.one(of: lot))
        case let .ask(question): self.question = question
        case .nothingLeft: break
        }
    }

    // MARK: Bars

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Text(name).font(.headline).lineLimit(1).opacity(isScrolled ? 1 : 0).accessibilityHidden(!isScrolled)
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu(.commonMore, systemImage: "ellipsis") {
                if let detail = page.value {
                    Button(.parentEditAction, systemImage: "pencil") { editor = .parent(detail.parent) }
                    Button(.parentMerge, systemImage: "arrow.triangle.merge") { editor = .merge(detail.parent) }
                    if !detail.products.isEmpty {
                        Section(.productEdit) {
                            ForEach(detail.products) { product in
                                Button(StockText.name(of: product)) { editor = .product(product) }
                            }
                        }
                    }
                    Section {
                        if !detail.products.isEmpty {
                            Menu(.deleteProduct, systemImage: "trash") {
                                ForEach(detail.products) { product in
                                    Button(StockText.title(of: product), role: .destructive) {
                                        deletion.ask([Deletable(product)])
                                    }
                                }
                            }
                        }
                        Button(.deleteParent, systemImage: "trash", role: .destructive) {
                            deletion.ask([Deletable(detail.parent)])
                        }
                    }
                    .disabled(changes.isSending)
                }
            }
            .tint(Theme.ink)
            .disabled(page.value == nil)
        }
    }

    /// There from the start, as they would pop in otherwise. Until the content has come they do nothing, and
    /// look so if it takes a while.
    private func actions(_ detail: ParentDetail?) -> some View {
        let isWaiting = detail == nil
        let lots = LotChoice.all(in: detail?.products ?? [])
        let hasNone = lots.isEmpty && !isWaiting
        return HStack(spacing: 10) {
            Button {
                if let detail { take(in: detail) }
            } label: {
                VStack(spacing: 0) {
                    Text(.stockTakeOut).font(.body.weight(.semibold))
                    Text(verbatim: isWaiting ? " " : takeOutHint(lots)).font(.footnote.weight(.medium))
                        .contentTransition(.opacity)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .foregroundStyle(hasNone ? Theme.secondary : Theme.onTint)
                .frame(maxWidth: .infinity, minHeight: 46)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .disabled(hasNone)
            // Not disabled while sending, as it would flash.
            .allowsHitTesting(!changes.isSending)
            addButton(detail)
        }
        .allowsHitTesting(!isWaiting)
        .accessibilityHidden(isWaiting)
        .opacity(isWaiting && isSlow ? 0.5 : 1)
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    /// While there is no product to put in, it adds one.
    @ViewBuilder private func addButton(_ detail: ParentDetail?) -> some View {
        Group {
            if let detail, detail.products.isEmpty {
                NewProductMenu(onScan: { onScan(detail.parent) }, onNewProduct: { editor = .add(detail) }) {
                    plus(.addNewProduct)
                }
            } else {
                Button { if let detail { editor = .add(detail) } } label: { plus(.parentPutOneIn) }.buttonStyle(.plain)
            }
        }
        .glassEffect(.regular.interactive(), in: .circle)
    }

    private func plus(_ title: LocalizedStringResource) -> some View {
        Label(title, systemImage: "plus")
            .labelStyle(.iconOnly)
            .font(.title2)
            .foregroundStyle(Theme.tint)
            .frame(width: 60, height: 60)
            .contentShape(.circle)
    }

    private func takeOutHint(_ lots: [LotChoice]) -> String {
        guard let first = lots.first else { return String(localized: .parentNoneAtHome) }
        if lots.count > 1 { return String(localized: .parentChooseWhich) }
        let expiry = first.lot.expiresOn.map {
            String(localized: .expiresOn(date: $0.date.formatted(.dateTime.day().month().year())))
        }
        // Of the one item that is taken.
        return [expiry ?? StockText.name(of: first.product), StockText.left(of: first.lot, in: first.product) ?? first.lot.weight.map { StockText.weight($0) }]
            .compactMap(\.self).joined(separator: ", ")
    }

    // MARK: Content

    @ViewBuilder private func content(_ detail: ParentDetail) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let notice = model.notice(page.notice) {
                PageNoticeView(notice: notice) { await refresh() }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(detail.parent.name)
                    .font(.wide(.largeTitle))
                    .foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
                ParentProductLabel(title: StockText.parentLabel(of: detail.products))
                if !total(of: detail.parent).isEmpty {
                    Text(total(of: detail.parent)).font(.subheadline).foregroundStyle(Theme.secondary)
                }
            }
            .padding(.horizontal, 20)
            shelf(detail.parent).padding(.top, 18)
            if let hint = StockText.uncounted(in: detail.parent) {
                Text(hint).font(.subheadline).foregroundStyle(Theme.attention).padding(.horizontal, 20).padding(.top, 12)
            }

            if !detail.products.isEmpty {
                Text(.parentProductsOf(parent: detail.parent.name)).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.secondary)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 20)
                    .padding(.top, 26)
            }
            ForEach(products(of: detail)) { product in
                section(product, of: detail).padding(.top, product.id == products(of: detail).first?.id ? 10 : 20)
            }
            if detail.products.isEmpty {
                Text(.parentNoProducts)
                    .foregroundStyle(Theme.secondary)
                    .padding(20)
            }
            if let event = detail.lastEvent { lastChange(event).padding(.top, 26) }
        }
        .padding(.bottom, 24)
    }

    /// "10 pieces in total, 1 opened"
    private func total(of parent: ParentSummary) -> String {
        let total = parent.count > 1 || parent.started > 0 ? parent.total : nil
        return [total.map { String(localized: .parentTotalSize(size: StockText.size($0))) }, StockText.opened(of: parent)]
            .compactMap(\.self).joined(separator: ", ")
    }

    /// Those at home first.
    private func products(of detail: ParentDetail) -> [Product] {
        detail.products.filter { $0.count > 0 } + detail.products.filter { $0.count == 0 }
    }

    private func shelf(_ parent: ParentSummary) -> some View {
        // Under large text the number needs the shelf for itself.
        let isStacked = textSize.isAccessibilitySize
        let countWidth = isStacked ? 0 : max(70, CGFloat("\(parent.count)".count) * countSize * 0.8)
        let start = isStacked ? 0 : countWidth + 4
        let line = ShelfLine(parent: parent, width: max(0, width - 40 - start), scale: 1.85, smallest: 1)
        let mark = parent.minimum.flatMap { $0.unit == .items ? line.end(of: Int($0.value)) : nil }.map { start + $0 }
        let minimum = parent.minimum.map(StockText.minimum)

        return VStack(alignment: .leading, spacing: 0) {
            let layout = isStacked
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(alignment: .bottom, spacing: 4))
            layout {
                Text("\(parent.count)")
                    .contentTransition(reducesMotion ? .identity : .numericText(value: Double(parent.count)))
                    .font(.system(size: countSize, weight: .bold).width(.expanded))
                    .monospacedDigit()
                    .foregroundStyle(Theme.ink)
                    .fixedSize()
                    .frame(height: countSize * 0.85, alignment: .bottom)
                    .frame(minWidth: isStacked ? nil : countWidth, alignment: .leading)
                ShelfLineView(line: line, labelLeads: false)
            }
            .frame(minHeight: 60, alignment: .bottom)
            .padding(.trailing, 20)
            ShelfBoard()
            MinimumMark(minimum: minimum, mark: mark, isStacked: isStacked)
                .padding(.trailing, 20)
        }
        .padding(.leading, 20)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            minimum.map { .parentLabel(count: parent.count, minimum: $0) } ?? .countAtHome(count: parent.count))
    }

    private func section(_ product: Product, of detail: ParentDetail) -> some View {
        let parent = detail.parent
        let art = PackageArt(shape: product.info.shape ?? .other, look: product.info.look, productId: product.id)
        return VStack(spacing: 0) {
            Button {
                editor = .product(product)
            } label: {
                HStack(alignment: .bottom, spacing: 12) {
                    PackageDrawing(art: art, scale: art.scale(filling: CGSize(width: 44, height: 44), limit: 1.6))
                        .frame(minWidth: 30)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(StockText.name(of: product)).font(.body.weight(.semibold))
                        if let size = product.info.size {
                            Text(StockText.size(size)).font(.subheadline).foregroundStyle(Theme.secondary)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text("\(product.count)").font(.wide(.title2)).monospacedDigit()
                        .contentTransition(reducesMotion ? .identity : .numericText(value: Double(product.count)))
                        .accessibilityLabel(.countAtHome(count: product.count))
                }
                .foregroundStyle(product.count == 0 ? Theme.secondary : Theme.ink)
                .padding(.bottom, 8)
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint(.productEditHint)
            ForEach(LotChoice.all(in: [product])) { choice in
                let content = StockText.content(of: choice.lot, in: product)
                // Also in the sheets, as the product may have others that hold something else.
                let name = [StockText.name(of: product), content].compactMap(\.self).joined(separator: ", ")
                LotRow(
                    lot: choice.lot, place: StockText.names(of: [choice.lot.locationId], in: locations).first ?? "",
                    content: content, canBeWeighed: parent.asksForWeight || choice.lot.weight != nil,
                    isDivisible: choice.lot.isDivisible(in: product),
                    asksHowMuch: parent.asksHowMuch(of: choice.lot, in: product),
                    onUse: { take(of: choice.lot, in: detail) },
                    onPart: { question = TakeQuestion(removal: $0, products: [product], asksForAmount: true, lot: choice.lot) },
                    onDiscard: { changes.perform(.discard(id: UUID(), lotId: choice.lot.id, count: $0)) },
                    onMove: { editor = .move(choice.lot, name) },
                    onExpiry: { editor = .expiry(choice.lot, name) },
                    onWeight: { editor = .weight(choice.lot, StockText.name(of: product)) },
                    onLeft: { editor = .left(choice.lot, product, StockText.name(of: product)) },
                    onCorrect: { editor = .correct(choice.lot, name) })
                    .padding(.leading, textSize.isAccessibilitySize ? 0 : 42)
                    .background(Theme.background)
                    .removalSwipes { take($0, of: choice.lot, in: detail) }
            }
        }
        .padding(.horizontal, 20)
    }

    private func lastChange(_ event: StockEvent) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(.parentLastChange).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    Text(StockText.sentence(for: event)).lineLimit(1)
                    Spacer(minLength: 12)
                    lastChangeDetail(event)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(StockText.sentence(for: event))
                    lastChangeDetail(event)
                }
            }
        }
        .foregroundStyle(Theme.ink)
        .padding(.horizontal, 20)
        .accessibilityElement(children: .combine)
    }

    private func lastChangeDetail(_ event: StockEvent) -> some View {
        Text(StockText.byline(event.userName, event.createdAt.formatted(.dateTime.weekday().day().month())))
            .font(.subheadline).foregroundStyle(Theme.secondary)
    }
}

/// The page before its content has come: the name, and grey shapes where the rest will be.
private struct ParentSkeleton: View {
    let name: String

    @ScaledMetric(relativeTo: .largeTitle) private var countSize: CGFloat = 64

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // As on the page itself, so that it stays where it is.
            Text(name)
                .font(.wide(.largeTitle))
                .foregroundStyle(Theme.ink)
                .padding(.horizontal, 20)
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    SkeletonLine(210, .subheadline)
                    SkeletonLine(90, .subheadline)
                }
                .padding(.top, 4)
                shelf.padding(.top, 18)
                SkeletonLine(150, .subheadline).padding(.top, 26)
                product.padding(.top, 10)
                product.padding(.top, 20)
            }
            .padding(.leading, 20)
            .skeletonPulse()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var shelf: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .bottom, spacing: 6) {
                SkeletonBlock(52, countSize * 0.7).padding(.trailing, 16)
                ForEach(0..<3, id: \.self) { _ in SkeletonBlock(34, 52) }
            }
            .padding(.bottom, 4)
            .frame(minHeight: 60, alignment: .bottom)
            Rectangle().fill(Theme.fill).frame(height: 3)
            SkeletonLine(60, .subheadline).padding(.top, 7)
        }
    }

    private var product: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .bottom, spacing: 12) {
                SkeletonBlock(30, 44)
                VStack(alignment: .leading, spacing: 0) {
                    SkeletonLine(180, .body)
                    SkeletonLine(50, .subheadline)
                }
                Spacer(minLength: 0)
                SkeletonLine(20, .title2)
            }
            .padding(.bottom, 8)
            VStack(alignment: .leading, spacing: 0) {
                Rectangle().fill(Theme.fill).frame(height: 1)
                HStack {
                    SkeletonLine(150, .callout)
                    Spacer(minLength: 0)
                    Capsule().fill(Theme.fill).frame(width: 58, height: 32)
                }
                .frame(minHeight: 48)
            }
            .padding(.leading, 42)
        }
        .padding(.trailing, 20)
    }
}

/// "at home" and "Keep at least 4" under the shelf, with a tick below the fourth package.
private struct MinimumMark: View {
    let minimum: String?
    /// From the start of the shelf. Nil if the package is not drawn.
    let mark: CGFloat?
    let isStacked: Bool

    var body: some View {
        let layout = isStacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(MarkLayout(mark: mark))
        layout {
            Text(.parentAtHome).foregroundStyle(Theme.secondary)
            if let minimum {
                Text(.parentKeepAtLeast(minimum: minimum)).fontWeight(.semibold).foregroundStyle(Theme.ink)
                if mark != nil, !isStacked { Rectangle().fill(Theme.ink).frame(width: 2, height: 12) }
            }
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, isStacked ? 7 : 0)
    }

    /// The text stands before the tick if there is room, otherwise after it.
    private struct MarkLayout: Layout {
        let mark: CGFloat?
        private let top: CGFloat = 7

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let height = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
            return CGSize(width: proposal.width ?? 0, height: top + height)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            let home = subviews[0].sizeThatFits(.unspecified).width
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY + top), proposal: .unspecified)
            guard subviews.count > 1 else { return }
            let text = subviews[1].sizeThatFits(.unspecified).width
            var x = bounds.width - text
            if let mark, subviews.count > 2 {
                subviews[2].place(at: CGPoint(x: bounds.minX + mark - 1, y: bounds.minY), proposal: .unspecified)
                x = mark - 8 - text
                if x < home + 12 { x = min(max(mark + 8, home + 12), bounds.width - text) }
            }
            subviews[1].place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + top), proposal: .unspecified)
        }
    }
}

private struct LotRow: View {
    let lot: Lot
    let place: String
    /// What is left in it, or its weight.
    let content: String?
    let canBeWeighed: Bool
    let isDivisible: Bool
    let asksHowMuch: Bool
    let onUse: () -> Void
    /// Only a part of one item
    let onPart: (Removal) -> Void
    let onDiscard: (Int) -> Void
    let onMove: () -> Void
    let onExpiry: () -> Void
    let onWeight: () -> Void
    let onLeft: () -> Void
    let onCorrect: () -> Void

    @Environment(StockChanges.self) private var changes
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        // Next to very large text, the button would leave too little room for a weight or a date.
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: 8))
        VStack(spacing: 0) {
            Rectangle().fill(Theme.hairline).frame(height: 1)
            layout {
                Menu {
                    // Otherwise the button next to it asks.
                    if isDivisible, !asksHowMuch {
                        Button(.lotTakeSome, systemImage: "circle.bottomhalf.filled") { onPart(.takeOut) }
                    }
                    Button(.lotMove, systemImage: "arrow.right", action: onMove)
                    Button(lot.expiresOn == nil ? .lotAddDate : .lotChangeDate, systemImage: "calendar", action: onExpiry)
                    if canBeWeighed {
                        Button(lot.weight == nil ? .lotAddWeight : .lotChangeWeight, systemImage: "scalemass", action: onWeight)
                    }
                    if isDivisible || lot.left != nil {
                        Button(.lotChangeLeft, systemImage: "gauge.with.dots.needle.33percent", action: onLeft)
                    }
                    if isDivisible { Button(.lotDiscardSome, systemImage: "trash") { onPart(.discard) } }
                    // "One" could be one egg.
                    let one: LocalizedStringResource =
                        !isDivisible ? .stockDiscardOne : lot.left == nil ? .discardWhole : .discardRest
                    Button(one, systemImage: "trash") { onDiscard(1) }
                    if lot.count > 1 {
                        Button(.stockDiscardAll(count: lot.count), systemImage: "trash") { onDiscard(lot.count) }
                    }
                    Button(.lotCorrect, systemImage: "number", action: onCorrect)
                } label: {
                    details
                }
                .buttonStyle(.plain)
                .allowsHitTesting(!changes.isSending)
                .accessibilityLabel(label)
                .accessibilityHint(canBeWeighed ? .lotHintWeighed : .lotHint)
                Button(action: onUse) {
                    Text(asksHowMuch ? .lotUseSome : .lotUse)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .foregroundStyle(Theme.tint)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 7)
                        .background(Theme.fill, in: .capsule)
                        .frame(minWidth: 44, minHeight: 48)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .allowsHitTesting(!changes.isSending)
                .accessibilityLabel(asksHowMuch ? .lotUseSomeOf(lot: label) : .lotUseOne(lot: label))
            }
            .padding(.bottom, textSize.isAccessibilitySize ? 10 : 0)
        }
    }

    private var details: some View {
        HStack(spacing: 8) {
            if textSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) { facts }
            } else {
                // The date goes below the location where both do not fit, as with longer words or names.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { facts }.lineLimit(1)
                    HStack(spacing: 8) {
                        count
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 8) { location; weighed }.lineLimit(1)
                            expiry
                        }
                    }
                    HStack(spacing: 8) {
                        count
                        VStack(alignment: .leading, spacing: 0) { location; weighed; expiry }
                    }
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "ellipsis").font(.footnote).foregroundStyle(Theme.secondary).accessibilityHidden(true)
        }
        .font(.callout)
        .foregroundStyle(Theme.ink)
        .multilineTextAlignment(.leading)
        .padding(.vertical, 6)
        .frame(minHeight: 48)
        .contentShape(.rect)
    }

    @ViewBuilder private var facts: some View {
        count
        location.frame(minWidth: 66, alignment: .leading)
        weighed
        expiry
    }

    private var count: some View {
        Text("\(lot.count)")
            .contentTransition(reducesMotion ? .identity : .numericText(value: Double(lot.count)))
            .fontWeight(.semibold)
            .monospacedDigit()
            .frame(minWidth: 18, alignment: .leading)
    }

    private var location: some View { Text(place).foregroundStyle(Theme.secondary) }

    @ViewBuilder private var weighed: some View {
        if let content {
            Text(content)
                .fontWeight(lot.left == nil ? .regular : .semibold)
                .foregroundStyle(lot.weight == nil && lot.left == nil ? Theme.secondary : Theme.ink)
        }
    }

    @ViewBuilder private var expiry: some View {
        if let date = lot.expiresOn {
            Text(.lotBy(date: date.date.formatted(.dateTime.day().month().year())))
                .foregroundStyle(date < LocalDate(.now) ? Theme.attention : Theme.ink)
        }
    }

    private var label: String {
        let date = lot.expiresOn.map {
            String(localized: .lotUseBy(date: $0.date.formatted(.dateTime.day().month(.wide).year())))
        }
        return ["\(lot.count)", place, content, date].compactMap(\.self).joined(separator: ", ")
    }
}

/// The same page over another one, such as the scanner.
struct ParentSheet: View {
    let api: any TinkeeperAPI
    @State var route: ParentRoute
    let locations: [Location]
    /// Closes this page, which lies over the scanner.
    var onScan: (ParentSummary) -> Void = { _ in }

    @Environment(StockChanges.self) private var changes
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ParentView(
                api: api, route: route, locations: locations, onScan: onScan, onMerged: { route = ParentRoute($0) })
                .id(route)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(.commonClose, systemImage: "xmark") { dismiss() }.tint(Theme.ink)
                    }
                }
        }
        .stockChangeProblem(changes)
        .onChange(of: changes.deletedParents) { _, deleted in
            if deleted.contains(route.id) { dismiss() }
        }
    }
}

#if DEBUG
#Preview("Loading") { ParentSkeleton(name: "Canned tomatoes") }

#Preview {
    let model = AppModel(api: ExampleAPI())
    NavigationStack {
        ParentView(
            api: ExampleAPI(), route: ParentRoute(id: UUID(), name: "Canned tomatoes"),
            locations: (try? ExampleAPI.load("stock", as: Stock.self).locations) ?? [])
    }
    .environment(model)
    .environment(StockChanges(api: ExampleAPI(), model: model))
}
#endif

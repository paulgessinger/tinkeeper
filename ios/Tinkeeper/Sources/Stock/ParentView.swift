import SwiftUI

/// Everything about one parent product: its products, their lots, and changes to them.
struct ParentView: View {
    let api: any TinkeeperAPI
    let route: ParentRoute
    let locations: [Location]
    var onLeaving: (Bool) -> Void = { _ in }
    /// This parent product is gone, its products are in another one.
    var onMerged: (ParentSummary) -> Void = { _ in }

    private enum Editor: Identifiable {
        case parent(ParentSummary)
        case product(Product)
        case add(ParentDetail, Product?)
        case correct(Lot, String)
        case move(Lot, String)
        case expiry(Lot, String)
        case merge(ParentSummary)

        var id: String {
            switch self {
            case .parent: "parent"
            case let .product(product): "product \(product.id)"
            case .add: "add"
            case let .correct(lot, _): "correct \(lot.id)"
            case let .move(lot, _): "move \(lot.id)"
            case let .expiry(lot, _): "expiry \(lot.id)"
            case .merge: "merge"
            }
        }
    }

    @Environment(AppModel.self) private var model
    @Environment(StockChanges.self) private var changes
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric(relativeTo: .largeTitle) private var countSize: CGFloat = 64
    @State private var page = PageLoader<ParentDetail>()
    @State private var editor: Editor?
    @State private var isChoosing = false
    @State private var chosen: Lot?
    @State private var width: CGFloat = 0
    @State private var isScrolled = false
    @State private var isLeaving = false
    @State private var merged: ParentSummary?
    @State private var hasSkeleton = true
    @State private var showsSkeleton = false
    /// The content has taken the place of the skeleton.
    @State private var isRevealed = false

    private var name: String { page.value?.parent.name ?? route.name }

    private var isLoading: Bool { page.value == nil && page.problem == nil }

    var body: some View {
        ScrollView {
            ZStack(alignment: .topLeading) {
                if let detail = page.value {
                    // Not a transition, which would make the menus appear with an animation of their own.
                    content(detail).opacity(isRevealed ? 1 : 0)
                }
                // Its name stays until the one below it is there, only the rest fades.
                if hasSkeleton {
                    ParentSkeleton(name: name, isShown: showsSkeleton && !isRevealed)
                        .opacity(page.value == nil && !isLoading ? 0 : 1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(!isLoading)
                }
            }
        }
        .onChange(of: page.value != nil) {
            withAnimation(.easeInOut(duration: 0.35)) { isRevealed = true } completion: { hasSkeleton = false }
        }
        .scrollDisabled(isLoading)
        .task {
            // Most answers come before that, and nothing should flash.
            guard (try? await Task.sleep(for: .milliseconds(200))) != nil, isLoading else { return }
            withAnimation(.easeOut(duration: 0.2)) { showsSkeleton = true }
        }
        .swipeActionsContainer()
        // An empty scroll view has no width of its own.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        .pullToRefresh { await load() }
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
                    actions(page.value).animation(.easeInOut(duration: 0.35), value: isLoading)
                }
            }
            // The tab bar appears in the same place.
            .opacity(isLeaving ? 0 : 1)
            .animation(.default, value: isLeaving)
        }
        .sheet(item: $editor) {
            guard let merged else { return }
            onMerged(merged)
            model.stockChanged()
        } content: { editor in
            switch editor {
            case let .parent(parent): ParentEditor(api: api, parent: parent, locations: locations)
            case let .product(product): ProductEditor(api: api, product: product, parent: page.value?.parent)
            case let .add(detail, product): AddStockSheet(detail: detail, locations: locations, product: product)
            case let .correct(lot, name): CorrectCountSheet(lot: lot, name: name)
            case let .move(lot, name): MoveSheet(lot: lot, name: name, locations: locations)
            case let .expiry(lot, name): LotExpirySheet(lot: lot, name: name)
            case let .merge(parent): MergeSheet(api: api, parent: parent) { merged = $0 }
            }
        }
        // Sent only once the sheet has gone, so that an error can be shown.
        .sheet(isPresented: $isChoosing) {
            if let lot = chosen { use(lot) }
            chosen = nil
        } content: {
            chooser
        }
    }

    private func load() async {
        await page.load(model, .parent(route.id)) { try await api.parent(route.id) }
    }

    private func use(_ lot: Lot) {
        changes.perform(.use(id: UUID(), lotId: lot.id, count: 1))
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
                guard let detail else { return }
                if let lot = LotChooser.onlyChoice(in: detail.products) { use(lot) } else { isChoosing = true }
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
            Button(.parentPutOneIn, systemImage: "plus") {
                if let detail { editor = .add(detail, nil) }
            }
            .labelStyle(.iconOnly)
            .font(.title2)
            .foregroundStyle(Theme.tint)
            .frame(width: 60, height: 60)
            .contentShape(.circle)
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .disabled(detail?.products.isEmpty == true)
        }
        .allowsHitTesting(!isWaiting)
        .accessibilityHidden(isWaiting)
        .opacity(isWaiting && showsSkeleton ? 0.5 : 1)
        .padding(.horizontal, 20)
        .padding(.top, 8)
    }

    private func takeOutHint(_ lots: [LotChoice]) -> String {
        guard let first = lots.first else { return String(localized: .parentNoneAtHome) }
        if lots.count > 1 { return String(localized: .parentChooseWhich) }
        guard let date = first.lot.expiresOn else { return StockText.name(of: first.product) }
        return String(localized: .expiresOn(date: date.date.formatted(.dateTime.day().month().year())))
    }

    private var chooser: some View {
        LotChooserSheet(products: page.value?.products ?? [], locations: locations) { lot in
            chosen = lot
            isChoosing = false
        }
    }

    // MARK: Content

    @ViewBuilder private func content(_ detail: ParentDetail) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let notice = page.notice {
                PageNoticeView(notice: notice) { await load() }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(detail.parent.name)
                    .font(.wide(.largeTitle))
                    .foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
                ParentProductLabel(title: StockText.parentLabel(of: detail.products))
                if let total = StockText.totalSize(of: detail.products), detail.parent.count > 1 {
                    Text(.parentTotalSize(size: StockText.size(total))).font(.subheadline).foregroundStyle(Theme.secondary)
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
                section(product).padding(.top, product.id == products(of: detail).first?.id ? 10 : 20)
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
                    .contentTransition(.numericText(value: Double(parent.count)))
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

    private func section(_ product: Product) -> some View {
        let art = PackageArt(shape: product.info.shape ?? .other, productId: product.id)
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
                        .contentTransition(.numericText(value: Double(product.count)))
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
                LotRow(
                    lot: choice.lot, place: StockText.names(of: [choice.lot.locationId], in: locations).first ?? "",
                    onUse: { use(choice.lot) },
                    onDiscard: { changes.perform(.discard(id: UUID(), lotId: choice.lot.id, count: $0)) },
                    onMove: { editor = .move(choice.lot, StockText.name(of: product)) },
                    onExpiry: { editor = .expiry(choice.lot, StockText.name(of: product)) },
                    onCorrect: { editor = .correct(choice.lot, StockText.name(of: product)) })
                    .padding(.leading, textSize.isAccessibilitySize ? 0 : 42)
                    .background(Theme.background)
                    .removalSwipes { changes.perform($0.one(of: choice.lot)) }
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
        Text("\(event.userName), \(event.createdAt.formatted(.dateTime.weekday().day().month()))")
            .font(.subheadline).foregroundStyle(Theme.secondary)
    }
}

/// The page before its content has come: the name, and grey shapes where the rest will be.
private struct ParentSkeleton: View {
    let name: String
    let isShown: Bool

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
                    line(210, .subheadline)
                    line(90, .subheadline)
                }
                .padding(.top, 4)
                shelf.padding(.top, 18)
                line(150, .subheadline).padding(.top, 26)
                product.padding(.top, 10)
                product.padding(.top, 20)
            }
            .padding(.leading, 20)
            .modifier(Pulse(isShown: isShown))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(.parentLoading(name: name))
    }

    private var shelf: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .bottom, spacing: 6) {
                block.frame(width: 52, height: countSize * 0.7).padding(.trailing, 16)
                ForEach(0..<3, id: \.self) { _ in block.frame(width: 34, height: 52) }
            }
            .padding(.bottom, 4)
            .frame(minHeight: 60, alignment: .bottom)
            Rectangle().fill(Theme.fill).frame(height: 3)
            line(60, .subheadline).padding(.top, 7)
        }
    }

    private var product: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .bottom, spacing: 12) {
                block.frame(width: 30, height: 44)
                VStack(alignment: .leading, spacing: 0) {
                    line(180, .body)
                    line(50, .subheadline)
                }
                Spacer(minLength: 0)
                line(20, .title2)
            }
            .padding(.bottom, 8)
            VStack(alignment: .leading, spacing: 0) {
                Rectangle().fill(Theme.fill).frame(height: 1)
                HStack {
                    line(150, .callout)
                    Spacer(minLength: 0)
                    Capsule().fill(Theme.fill).frame(width: 58, height: 32)
                }
                .frame(minHeight: 48)
            }
            .padding(.leading, 42)
        }
        .padding(.trailing, 20)
    }

    private var block: some View { RoundedRectangle(cornerRadius: 6).fill(Theme.fill) }

    /// As high as a line of text, whatever the text size.
    private func line(_ width: CGFloat, _ font: Font) -> some View {
        Text(verbatim: " ").font(font).frame(width: width).overlay {
            RoundedRectangle(cornerRadius: 5).fill(Theme.fill).padding(.vertical, 3)
        }
    }

    private struct Pulse: ViewModifier {
        let isShown: Bool
        @Environment(\.accessibilityReduceMotion) private var reducesMotion

        func body(content: Content) -> some View {
            content
                .phaseAnimator(reducesMotion ? [1] : [1, 0.55]) { view, opacity in
                    view.opacity(opacity)
                } animation: { _ in .easeInOut(duration: 0.8) }
                .opacity(isShown ? 1 : 0)
        }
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
    let onUse: () -> Void
    let onDiscard: (Int) -> Void
    let onMove: () -> Void
    let onExpiry: () -> Void
    let onCorrect: () -> Void

    @Environment(StockChanges.self) private var changes
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Theme.hairline).frame(height: 1)
            HStack(spacing: 8) {
                Menu {
                    Button(.lotMove, systemImage: "arrow.right", action: onMove)
                    Button(lot.expiresOn == nil ? .lotAddDate : .lotChangeDate, systemImage: "calendar", action: onExpiry)
                    Button(.stockDiscardOne, systemImage: "trash") { onDiscard(1) }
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
                .accessibilityHint(.lotHint)
                Button(action: onUse) {
                    Text(.lotUse)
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
                .accessibilityLabel(.lotUseOne(lot: label))
            }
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
                        VStack(alignment: .leading, spacing: 0) { location; expiry }
                    }
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "ellipsis").font(.footnote).foregroundStyle(Theme.secondary)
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
        expiry
    }

    private var count: some View {
        Text("\(lot.count)")
            .contentTransition(.numericText(value: Double(lot.count)))
            .fontWeight(.semibold)
            .monospacedDigit()
            .frame(minWidth: 18, alignment: .leading)
    }

    private var location: some View { Text(place).foregroundStyle(Theme.secondary) }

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
        return ["\(lot.count)", place, date].compactMap(\.self).joined(separator: ", ")
    }
}

/// The same page over another one, such as the scanner.
struct ParentSheet: View {
    let api: any TinkeeperAPI
    @State var route: ParentRoute
    let locations: [Location]

    @Environment(StockChanges.self) private var changes
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ParentView(api: api, route: route, locations: locations, onMerged: { route = ParentRoute($0) })
                .id(route)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(.commonClose, systemImage: "xmark") { dismiss() }.tint(Theme.ink)
                    }
                }
        }
        .stockChangeProblem(changes)
    }
}

#if DEBUG
#Preview("Loading") { ParentSkeleton(name: "Canned tomatoes", isShown: true) }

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

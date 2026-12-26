import SwiftUI

/// A parent product's page. The name is shown until the page has loaded.
nonisolated struct ParentRoute: Hashable, Identifiable {
    let id: UUID
    let name: String
}

nonisolated extension ParentRoute {
    init(_ parent: ParentRef) { self.init(id: parent.id, name: parent.name) }
    init(_ parent: ParentSummary) { self.init(id: parent.id, name: parent.name) }
}

/// Home: everything there is, standing on shelves.
struct StockView: View {
    let api: any TinkeeperAPI
    var onOpenInbox: () -> Void = {}
    /// Leads to the scanner, for a new product of this parent product.
    var onScan: (ParentSummary) -> Void = { _ in }

    /// What a swipe needs to know first, and adding what was searched for.
    private enum Question: Identifiable {
        case take(TakeQuestion)
        case putIn(ParentDetail)
        case addNew(String)
        /// By typing, without having searched before.
        case add

        var id: String {
            switch self {
            case let .take(question): "out \(question.id)"
            case let .putIn(detail): "in \(detail.parent.id)"
            case let .addNew(name): "new \(name)"
            case .add: "add"
            }
        }
    }

    @Environment(AppModel.self) private var model
    @Environment(StockChanges.self) private var changes
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @State private var path: [ParentRoute] = []
    @State private var isLeavingPage = false
    @State private var question: Question?
    @State private var chosen: EventRequest?
    /// To be opened once the sheet has gone.
    @State private var scansFor: ParentSummary?
    @State private var isAsking = false
    @State private var isReadingReceipt = false
    @State private var isShowingRefused = false
    @State private var sortsOut = false
    /// An older server has no receipts.
    @State private var canReadReceipts = false
    @State private var stock = PageLoader<Stock>()
    @State private var found = PageLoader<[ParentSummary]>()
    @State private var filter = StockList.Filter.all
    /// Last time, so that the skeleton looks like what will come.
    @AppStorage("hasUseSoon") private var hasUseSoon = false
    @AppStorage("stockOrder") private var order = StockList.Order.name
    @State private var query = ""
    @State private var isSearching = false
    @State private var width: CGFloat = 0

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var isLoading: Bool { stock.value == nil && stock.problem == nil }

    /// Also while going back to it.
    private var isHome: Bool { path.isEmpty || isLeavingPage }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                if let stock = stock.value {
                    content(stock)
                }
            }
            .skeleton(isLoading: isLoading) { StockSkeleton(hasUseSoon: hasUseSoon) }
            .scrollDisabled(isLoading)
            .swipeActionsContainer()
            .overlay { placeholder }
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
            .background(Theme.background)
            .pullToRefresh { await refresh() }
            .task(id: model.stockRevision) { await load() }
            .task(id: SearchKey(query: trimmedQuery, revision: model.stockRevision)) { await search() }
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle(.stockTitle)
            .pageTitleStyle()
            .toolbar { toolbar }
            .safeAreaInset(edge: .bottom, spacing: 0) { ChangeConfirmation() }
            // Sent only once the sheet has gone, so that an error can be shown.
            .sheet(item: $question) {
                if let chosen { changes.perform(chosen) }
                if let scansFor { onScan(scansFor) }
                (chosen, scansFor) = (nil, nil)
            } content: { question in
                switch question {
                case let .take(question):
                    TakeSheet(question: question, locations: stock.value?.locations ?? []) { lot, amount in
                        chosen = question.removal.one(of: lot, amount: amount)
                        self.question = nil
                    }
                case let .putIn(detail): addSheet(.parent(detail))
                case let .addNew(name): addSheet(.named(name))
                case .add: addSheet(.search)
                }
            }
            .sheet(isPresented: $isReadingReceipt) { ReceiptFlow(api: api) }
            .sheet(isPresented: $isShowingRefused) {
                if sortsOut { onOpenInbox() }
                sortsOut = false
            } content: {
                if let syncing = model.syncing {
                    RefusedChangesView(syncing: syncing) {
                        sortsOut = true
                        isShowingRefused = false
                    }
                }
            }
            .task { canReadReceipts = await ReceiptModel.isAvailable(with: api) }
            .navigationDestination(for: ParentRoute.self) { route in
                ParentView(
                    api: api, route: route, locations: stock.value?.locations ?? [], onScan: onScan,
                    // After a merge another page has taken the place of the one that leaves.
                    onLeaving: { isLeavingPage = $0 && path.last == route },
                    onMerged: { path = [ParentRoute($0)] })
                    .id(route)
            }
        }
        // Over the navigation bar, which stays there without its buttons: the list would jump without it.
        .overlay(alignment: .top) {
            if isSearching, isHome {
                SearchBar(prompt: .stockSearchPrompt, text: $query) {
                    withAnimation(reducesMotion ? nil : .default) {
                        isSearching = false
                        query = ""
                    }
                }
                .transition(.opacity)
            }
        }
        // Hidden from here and not by the page itself: then the bar would only come back, without an animation,
        // once the page has gone.
        .showsTabBar(isHome)
        .animation(reducesMotion ? nil : .default, value: isHome)
        .onChange(of: path) { isLeavingPage = false }
        .onChange(of: changes.deletedParents) { path.removeAll { changes.deletedParents.contains($0.id) } }
    }

    private func addSheet(_ start: AddByHand.Start) -> some View {
        AddSheet(api: api, start: start, locations: stock.value?.locations ?? [], onScan: { scansFor = $0 })
    }

    // MARK: Loading

    private struct SearchKey: Hashable {
        let query: String
        let revision: Int
    }

    private func refresh() async {
        await model.sync()
        await load()
    }

    private func load() async {
        await stock.load(model) { try await api.stock() }
        if let stock = stock.value {
            filter = StockList.valid(filter, in: stock)
            hasUseSoon = !stock.useSoon.isEmpty
        }
    }

    private func search() async {
        let query = trimmedQuery
        guard !query.isEmpty else { return found = PageLoader() }
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        await found.load(model) { try await api.parents(matching: query) }
    }

    // MARK: Content

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        PageTitle(text: .stockTitle, isHidden: isSearching)
        if !isSearching {
            ToolbarItem(placement: .topBarTrailing) {
                Button(.stockSearch, systemImage: "magnifyingglass") {
                    withAnimation(reducesMotion ? nil : .default) { isSearching = true }
                }
                    .tint(Theme.ink)
            }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            // The two ways to put something in without scanning it. A fourth button would not fit next to the title:
            // all of these would then be hidden in a menu.
            ToolbarItemGroup(placement: .topBarTrailing) {
                // Only where the server can match the lines, see "Receipts" in the design.
                if canReadReceipts {
                    Button(.receiptTitle, systemImage: "receipt") { isReadingReceipt = true }
                        .tint(Theme.ink)
                }
                Button(.addTitle, systemImage: "plus") { question = .add }
                    .tint(Theme.ink)
            }
        }
    }

    @ViewBuilder private func content(_ stock: Stock) -> some View {
        let isHomeList = trimmedQuery.isEmpty
        // What was deleted goes at once, also if the stock cannot be loaded again.
        let parents = (isHomeList ? StockList.parents(in: stock, filter: filter, order: order) : results(in: stock))
            .filter { !changes.deletedParents.contains($0.id) }
        LazyVStack(alignment: .leading, spacing: 0) {
            if let notice = model.notice(self.stock.notice) {
                PageNoticeView(notice: notice) { await refresh() }
            }
            if isHomeList {
                if !stock.useSoon.isEmpty { UseSoonShelf(lots: stock.useSoon, onRemove: remove) }
                if let count = model.syncing?.state.refused.count, count > 0 {
                    waiting(.stockRefused(count: count), icon: "exclamationmark.triangle") { isShowingRefused = true }
                }
                if let server = model.unfinishedServer {
                    waiting(
                        .connectUnfinished(server: ServerAddress.display(server)), icon: "arrow.up.circle"
                    ) { model.connect() }
                }
                if stock.inboxCount > 0 {
                    waiting(.stockInbox(count: stock.inboxCount), icon: "tray.full", action: onOpenInbox)
                }
                if !parents.isEmpty || filter != .all { filters(stock) }
            } else if self.stock.notice == nil, let notice = found.notice {
                PageNoticeView(notice: notice) { await search() }
            }
            // One list for both, so that a row found by searching moves up instead of being replaced.
            rows(parents, in: stock)
            if !isHomeList { searchEnd(parents, in: stock) }
        }
        .padding(.bottom, 24)
        // Filtering, sorting and searching. What the server changes is animated by the loader.
        .animation(
            reducesMotion ? nil : .snappy(duration: 0.3),
            value: Shown(isHomeList: isHomeList, filter: filter, parents: parents.map(\.id)))
    }

    private struct Shown: Equatable {
        let isHomeList: Bool
        let filter: StockList.Filter
        let parents: [UUID]
    }

    /// What is already here answers at once, the server adds what is not in stock.
    private func results(in stock: Stock) -> [ParentSummary] {
        let parents = found.value ?? stock.parents.filter { $0.name.localizedStandardContains(trimmedQuery) }
        return StockList.sorted(parents, by: order)
    }

    /// Below what was found. Nothing is said until the server has answered.
    @ViewBuilder private func searchEnd(_ parents: [ParentSummary], in stock: Stock) -> some View {
        if found.value != nil || found.problem != nil {
            if StockList.find(trimmedQuery, in: parents + stock.parents) == nil {
                Button { question = .addNew(trimmedQuery) } label: {
                    Label(.addNewNamed(name: trimmedQuery), systemImage: "plus")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Theme.tint)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 20)
            }
            if parents.isEmpty, found.problem == nil {
                ContentUnavailableView.search(text: trimmedQuery).padding(.top, 40)
            }
        }
    }

    private func rows(_ parents: [ParentSummary], in stock: Stock) -> some View {
        ForEach(parents) { parent in
            NavigationLink(value: ParentRoute(parent)) {
                StockRow(parent: parent, locations: stock.locations, width: width)
            }
            .buttonStyle(.plain)
            .removalSwipes(isEnabled: parent.count > 0) { remove(parent, by: $0) }
            .swipeActions(edge: .leading) {
                Button(.stockPutIn, systemImage: "plus") { putIn(parent) }.tint(Theme.brand)
            }
        }
    }

    // MARK: Swiping

    /// One item. Asks which if there is a choice, and how much of it, as everywhere.
    private func remove(_ parent: ParentSummary, by removal: Removal) {
        remove(parent.id, by: removal) { _ in nil }
    }

    private func remove(_ expiring: ExpiringLot, by removal: Removal) {
        remove(expiring.parent.id, by: removal) { detail in
            detail.products.lazy.flatMap(\.lots).first { $0.id == expiring.lotId }
        }
    }

    private func remove(_ parentId: UUID, by removal: Removal, of lot: @escaping (ParentDetail) -> Lot?) {
        withDetail(of: parentId) { detail in
            switch TakeQuestion.start(removal, of: lot(detail), in: detail) {
            case let .take(lot): changes.perform(removal.one(of: lot))
            case let .ask(new): question = .take(new)
            case .nothingLeft:
                changes.fail(String(localized: .stockNoneLeft))
                model.stockChanged()
            }
        }
    }

    private func putIn(_ parent: ParentSummary) {
        withDetail(of: parent.id) { question = .putIn($0) }
    }

    /// The list does not know the lots.
    private func withDetail(of parentId: UUID, _ act: @escaping (ParentDetail) -> Void) {
        guard !isAsking, !changes.isSending else { return }
        isAsking = true
        Task {
            defer { isAsking = false }
            do {
                act(try await api.parent(parentId))
            } catch {
                if let message = model.report(error) { changes.fail(message) }
            }
        }
    }

    private func filters(_ stock: Stock) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                sorting
                chip(String(localized: .stockFilterAll), .all)
                let low = StockList.lowCount(in: stock)
                if low > 0 { chip(String(localized: .stockFilterLow(count: low)), .low) }
                ForEach(StockList.locations(in: stock)) { chip($0.name, .location($0.id)) }
            }
            .padding(.horizontal, 20)
        }
        .padding(.top, 8)
    }

    /// Looks like a ``FilterChip``.
    private var sorting: some View {
        Menu {
            Picker(.stockSortBy, selection: $order) {
                ForEach(StockList.Order.allCases, id: \.self) { Text($0.title) }
            }
        } label: {
            // A letter gives it the height of the other chips.
            Text(verbatim: "A").hidden()
                .overlay { Image(systemName: "arrow.up.arrow.down").fixedSize() }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Theme.ink)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Theme.fill, in: .capsule)
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(.stockSort)
        .accessibilityValue(Text(order.title))
    }

    private func chip(_ title: String, _ value: StockList.Filter) -> some View {
        FilterChip(title: title, isOn: filter == value) { filter = value }
    }

    private func waiting(_ text: LocalizedStringResource, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).foregroundStyle(Theme.tint).accessibilityHidden(true)
                // Or the address of a server becomes a link.
                Text(verbatim: String(localized: text))
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.secondary)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: 48)
            .background(Theme.fill, in: .rect(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 20)
        .padding(.top, 16)
    }

    @ViewBuilder private var placeholder: some View {
        if let stock = stock.value {
            if trimmedQuery.isEmpty, StockList.parents(in: stock, filter: .all, order: order).isEmpty, stock.useSoon.isEmpty {
                ContentUnavailableView(
                    .stockEmpty, systemImage: "square.stack.3d.up",
                    description: Text(.stockEmptyHint))
            }
        } else if let problem = stock.problem {
            LoadingFailed(message: problem) { await load() }
        }
    }
}

/// Home before its content has come.
private struct StockSkeleton: View {
    let hasUseSoon: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if hasUseSoon { useSoon }
            HStack(spacing: 7) {
                ForEach([34, 42, 66, 72, 80], id: \.self) { width in
                    Capsule().fill(Theme.fill).frame(width: width, height: 32).frame(height: 44)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            ForEach(Array([(120, 60, 3), (90, 110, 5), (150, 60, 2), (80, 60, 4), (110, 60, 1), (130, 90, 3), (90, 60, 2)].enumerated()), id: \.offset) {
                row(name: $1.0, places: $1.1, packages: $1.2)
            }
        }
        .skeletonPulse()
    }

    private var useSoon: some View {
        VStack(alignment: .leading, spacing: 4) {
            SkeletonLine(70, .subheadline).padding(.horizontal, 20)
            HStack(alignment: .top, spacing: 0) {
                ForEach(0..<3, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 0) {
                        SkeletonBlock(42, 40).frame(height: 48, alignment: .bottom)
                        SkeletonBlock(74, 20).padding(.top, 6)
                        SkeletonLine(84, .subheadline).padding(.top, 3)
                    }
                    .frame(width: 123, alignment: .leading)
                }
            }
            .padding(.leading, 20)
            .background(alignment: .top) { board.padding(.top, 48) }
        }
        .padding(.top, 4)
    }

    private func row(name: CGFloat, places: CGFloat, packages: Int) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .bottom, spacing: 3) {
                VStack(alignment: .leading, spacing: 2) {
                    SkeletonLine(name, .body)
                    SkeletonLine(places, .subheadline)
                }
                .padding(.vertical, 9)
                Spacer(minLength: 0)
                ForEach(0..<packages, id: \.self) { _ in SkeletonBlock(18, 34) }
                SkeletonLine(24, .title).padding(.leading, 21).padding(.bottom, 6)
            }
            .padding(.trailing, 20)
            .frame(minHeight: 63, alignment: .bottom)
            board
        }
        .padding(.leading, 20)
    }

    private var board: some View { Rectangle().fill(Theme.fill).frame(height: 3) }
}

/// One parent product on its own shelf.
struct StockRow: View {
    let parent: ParentSummary
    let locations: [Location]
    /// Of the whole list.
    let width: CGFloat

    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @ScaledMetric(relativeTo: .title) private var digitWidth: CGFloat = 23

    private var isStacked: Bool { textSize.isAccessibilitySize }
    /// With room between the packages and the number.
    private var countWidth: CGFloat { max(46, digitWidth * CGFloat("\(parent.count)".count) + 12) }

    var body: some View {
        VStack(spacing: 0) {
            let layout = isStacked
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                : AnyLayout(HStackLayout(alignment: .bottom, spacing: 10))
            layout {
                VStack(alignment: .leading, spacing: 2) {
                    Text(parent.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(isStacked ? 4 : 2)
                    // The minimum stands last, and has to stay visible after two places and a total.
                    subtitle.contentTransition(.opacity).font(.subheadline).lineLimit(isStacked ? 5 : 3)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 9)
                HStack(alignment: .bottom, spacing: 0) {
                    ShelfLineView(line: ShelfLine(parent: parent, width: packagesWidth))
                        .frame(maxWidth: isStacked ? .infinity : nil, alignment: .trailing)
                    Text("\(parent.count)")
                        .contentTransition(reducesMotion ? .identity : .numericText(value: Double(parent.count)))
                        .font(.wide(.title))
                        .monospacedDigit()
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .padding(.leading, 12)
                        .frame(width: countWidth, alignment: .trailing)
                        .padding(.bottom, 6)
                }
            }
            .padding(.trailing, 20)
            .frame(minHeight: 63, alignment: .bottom)
            ShelfBoard()
        }
        .padding(.leading, 20)
        .contentShape(.rect)
        // Rows that pass each other do not show through.
        .background(Theme.background)
        // Moves as a whole, whatever changes in it at the same time.
        .geometryGroup()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(StockText.label(for: parent, locations: locations))
    }

    /// Names keep about half of the row, whatever is in stock.
    private var packagesWidth: CGFloat {
        let row = max(0, width - 40 - countWidth)
        return isStacked ? row : min(row * 0.52, 220)
    }

    private var subtitle: Text {
        let known = (StockText.names(of: StockList.locations(of: parent), in: locations)
            + [StockText.productCount(of: parent), StockText.total(of: parent), StockText.opened(of: parent)].compactMap(\.self)).joined(separator: ", ")
        let start = Text(known).foregroundStyle(Theme.secondary)
        guard parent.isLow, let minimum = parent.minimum else { return start }
        let keep = Text(.stockKeep(minimum: StockText.minimum(minimum))).foregroundStyle(Theme.attention).fontWeight(.semibold)
        return known.isEmpty ? keep : Text("\(start)\(Text(", ").foregroundStyle(Theme.secondary))\(keep)")
    }
}

/// What to use first, with its date hanging from the shelf.
private struct UseSoonShelf: View {
    let lots: [ExpiringLot]
    let onRemove: (ExpiringLot, Removal) -> Void
    @Environment(StockChanges.self) private var changes

    @ScaledMetric(relativeTo: .subheadline) private var itemWidth: CGFloat = 123
    private let standHeight: CGFloat = 48

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(.stockUseSoon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.secondary)
                .padding(.horizontal, 20)
                .accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(lots) { lot in
                        NavigationLink(value: ParentRoute(lot.parent)) { item(lot) }
                            .buttonStyle(.plain)
                            // They stand side by side, so there is no swipe.
                            .contextMenu { actions(lot) }
                    }
                }
                .padding(.leading, 20)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .background(alignment: .top) { ShelfBoard().padding(.top, standHeight) }
        }
        .padding(.top, 4)
    }

    @ViewBuilder private func actions(_ lot: ExpiringLot) -> some View {
        Button(.stockTakeOneOut, systemImage: "minus") { onRemove(lot, .takeOut) }
        Button(.stockDiscardOne, systemImage: "trash") { onRemove(lot, .discard) }
        if lot.count > 1 {
            Button(.stockDiscardAll(count: lot.count), systemImage: "trash") {
                changes.perform(.discard(id: UUID(), lotId: lot.id, count: lot.count))
            }
        }
    }

    private func item(_ lot: ExpiringLot) -> some View {
        let art = PackageArt(shape: lot.shape, look: lot.look, productId: lot.productId)
        return VStack(alignment: .leading, spacing: 0) {
            PackageDrawing(art: art, scale: art.scale(filling: CGSize(width: 55, height: 42)))
                .frame(height: standHeight, alignment: .bottom)
            Text(lot.expiresOn.date, format: .dateTime.weekday().day().month())
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.onTag)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Theme.tag, in: .rect(bottomLeadingRadius: 5, bottomTrailingRadius: 5))
                .padding(.top, 3)
            Text(lot.parent.name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.ink)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .padding(.top, 4)
                .padding(.trailing, 10)
            if let content = StockText.content(of: lot) {
                Text(verbatim: content)
                    .font(.footnote)
                    .foregroundStyle(Theme.secondary)
                    .padding(.trailing, 10)
            }
        }
        .frame(width: itemWidth, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(StockText.label(for: lot))
    }
}

/// The page still shows what was loaded before.
struct PageNoticeView: View {
    let notice: PageNotice
    let retry: () async -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: isProblem ? "exclamationmark.triangle" : "wifi.slash")
                .foregroundStyle(isProblem ? Theme.attention : Theme.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(text)
                if unsent > 0 { Text(.commonUnsent(count: unsent)) }
            }
            .font(.footnote)
            .foregroundStyle(Theme.ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            Button(.commonRetry) { Task { await retry() } }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.tint)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
                .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Theme.fill, in: .rect(cornerRadius: 16))
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    private var isProblem: Bool { if case .problem = notice { true } else { false } }

    /// Changes the server does not have
    private var unsent: Int {
        switch notice {
        case let .problem(_, unsent), let .old(_, _, unsent): unsent
        }
    }

    private var text: LocalizedStringResource {
        switch notice {
        case let .problem(reason, _): .commonOutdated(reason: reason)
        case let .old(date, isOffline: true, _): .commonOfflineAsOf(date: StockText.moment(date))
        case let .old(date, isOffline: false, _): .commonAsOf(date: StockText.moment(date))
        }
    }
}

struct LoadingFailed: View {
    let message: String
    let retry: () async -> Void

    var body: some View {
        ContentUnavailableView {
            Label(.commonLoadFailed, systemImage: "wifi.exclamationmark")
        } description: {
            Text(message)
        } actions: {
            Button { Task { await retry() } } label: { Text(.commonTryAgain).foregroundStyle(Theme.onTint) }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
        }
    }
}

#if DEBUG
#Preview {
    let model = AppModel(api: ExampleAPI())
    StockView(api: ExampleAPI())
        .environment(model)
        .environment(StockChanges(api: ExampleAPI(), model: model))
}
#endif

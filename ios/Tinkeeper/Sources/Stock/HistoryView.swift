import SwiftUI

struct HistoryView: View {
    let api: any TinkeeperAPI
    /// Leads to the scanner, for a new product of this parent product.
    private let onScan: (ParentSummary) -> Void

    @Environment(AppModel.self) private var model
    @Environment(StockChanges.self) private var changes
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @State private var history: HistoryPages
    /// For the pages of parent products.
    @State private var locations: [Location] = []
    @State private var path: [ParentRoute] = []
    @State private var isLeavingPage = false

    private var isLoading: Bool { history.events.isEmpty && !history.isLoaded && history.problem == nil }

    /// Also while going back to it.
    private var isHistory: Bool { path.isEmpty || isLeavingPage }

    init(api: any TinkeeperAPI, onScan: @escaping (ParentSummary) -> Void = { _ in }) {
        self.api = api
        self.onScan = onScan
        _history = State(initialValue: HistoryPages(api: api))
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if let notice = model.notice(history.notice) {
                    PageNoticeView(notice: notice) { await refresh() }
                        .listRowInsets(.init())
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                ForEach(HistoryDay.days(of: history.events)) { day in
                    Section {
                        ForEach(day.events) { row($0) }
                    } header: {
                        Text(day.title()).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.secondary)
                            .listRowInsets(.init(top: 8, leading: 20, bottom: 4, trailing: 20))
                    }
                }
                if history.hasMore { more }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .skeleton(isLoading: isLoading) {
                VStack(alignment: .leading, spacing: 0) {
                    SkeletonLine(60, .subheadline).padding(.top, 8).padding(.bottom, 4)
                    ForEach(0..<8, id: \.self) { EventSkeleton(index: $0) }
                }
                .padding(.leading, 20)
                .skeletonPulse()
            }
            .scrollDisabled(isLoading)
            .background(Theme.background)
            .overlay { placeholder }
            .contentMargins(.top, 0, for: .scrollContent)
            .pullToRefresh { await refresh() }
            .task(id: model.stockRevision) { await history.reload(model) }
            .navigationTitle(.historyTitle)
            .pageTitleStyle()
            .toolbar { PageTitle(text: .historyTitle) }
            .safeAreaInset(edge: .bottom, spacing: 0) { ChangeConfirmation() }
            .navigationDestination(for: ParentRoute.self) { route in
                ParentView(
                    api: api, route: route, locations: locations, onScan: onScan,
                    onLeaving: { isLeavingPage = $0 && path.last == route },
                    onMerged: { path = [ParentRoute($0)] })
                    .id(route)
                    .task { await loadLocations() }
            }
        }
        // Not hidden by the page itself, for the same reason as in ``StockView``.
        .showsTabBar(isHistory)
        .animation(reducesMotion ? nil : .default, value: isHistory)
        .onChange(of: path) { isLeavingPage = false }
        .onChange(of: changes.deletedParents) { path.removeAll { changes.deletedParents.contains($0.id) } }
        .task { await loadLocations() }
    }

    private func refresh() async {
        await model.sync()
        await history.reload(model)
    }

    private func loadLocations() async { await model.loadLocations(from: api) { locations = $0 } }

    private func row(_ event: StockEvent) -> some View {
        let canUndo = changes.canUndo(event)
        return HStack(alignment: .top, spacing: 12) {
            Group {
                if changes.hasPage(event) {
                    Button { path.append(ParentRoute(event.parent)) } label: { summary(event) }
                        .buttonStyle(.plain)
                        .accessibilityHint(.parentOpenHint)
                } else {
                    summary(event)
                }
            }
            .accessibilityActions {
                if canUndo { undoButton(event) }
            }
            if canUndo {
                Menu(.commonMore, systemImage: "ellipsis") { undoButton(event) }
                    .labelStyle(.iconOnly)
                    .foregroundStyle(Theme.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 2)
        .frame(minHeight: 48)
        .listRowInsets(.init(top: 4, leading: 20, bottom: 4, trailing: 12))
        .listRowBackground(Color.clear)
        .listRowSeparatorTint(Theme.hairline)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if canUndo { undoButton(event).tint(Theme.brand) }
        }
    }

    private func summary(_ event: StockEvent) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: event.type.symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(event.isUndone || event.type == .undo ? Theme.secondary : Theme.tint)
                .frame(width: 24)
                .padding(.top, 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(StockText.sentence(for: event))
                    .strikethrough(event.isUndone)
                    .foregroundStyle(event.isUndone || event.type == .undo ? Theme.secondary : Theme.ink)
                PartOfLabel(parent: event.parent.name, hasPage: changes.hasPage(event))
                Text(detail(event)).font(.subheadline).foregroundStyle(Theme.secondary)
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    private func undoButton(_ event: StockEvent) -> some View {
        Button(.commonUndo, systemImage: "arrow.uturn.backward") { changes.undo(event.id) }
            .disabled(changes.isSending)
    }

    private func detail(_ event: StockEvent) -> String {
        let time = event.createdAt.formatted(date: .omitted, time: .shortened)
        return StockText.byline(event.userName, time) + (event.isUndone ? ", \(String(localized: .historyUndone))" : "")
    }

    private var more: some View {
        HStack {
            if history.moreProblem != nil {
                Button(.historyMoreFailed) { Task { await history.loadMore(model) } }
                    .font(.subheadline)
            } else {
                VStack(spacing: 0) {
                    ForEach(0..<2, id: \.self) { EventSkeleton(index: $0) }
                }
                .skeletonPulse(after: .zero)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(.commonLoading)
                .task(id: history.next) { await history.loadMore(model) }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .listRowInsets(.init(top: 0, leading: 20, bottom: 0, trailing: 0))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    @ViewBuilder private var placeholder: some View {
        if history.events.isEmpty {
            if let problem = history.problem {
                LoadingFailed(message: problem) { await history.reload(model) }
            } else if history.isLoaded {
                ContentUnavailableView(
                    .historyEmpty, systemImage: "clock",
                    description: Text(.historyEmptyHint))
            }
        }
    }
}

/// A change that has not loaded yet.
private struct EventSkeleton: View {
    let index: Int

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                Circle().fill(Theme.fill).frame(width: 18, height: 18).frame(width: 24).padding(.top, 3)
                VStack(alignment: .leading, spacing: 2) {
                    SkeletonLine([190, 220, 160, 205][index % 4], .body)
                    SkeletonLine([110, 130, 100, 90][index % 4], .subheadline)
                    SkeletonLine(80, .subheadline)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 6)
            Rectangle().fill(Theme.fill).frame(height: 1).padding(.leading, 36)
        }
    }
}

/// The events loaded so far, newest first.
@Observable
final class HistoryPages {
    private(set) var events: [StockEvent] = []
    private(set) var next: UUID?
    private(set) var isLoaded = false
    private(set) var problem: String?
    private(set) var moreProblem: String?
    var hasMore: Bool { next != nil }

    var notice: PageNotice? { events.isEmpty ? nil : problem.map { .problem($0) } }

    private let api: any TinkeeperAPI
    @ObservationIgnored private var latest = 0

    init(api: any TinkeeperAPI) {
        self.api = api
    }

    /// As far back as before, because older events may have been undone since.
    func reload(_ model: AppModel) async {
        latest += 1
        let current = latest
        let count = events.count
        await Task {
            do {
                var page = try await api.history(before: nil)
                var loaded = page.events
                while loaded.count < count, let before = page.nextBefore {
                    page = try await api.history(before: before)
                    loaded += page.events
                }
                guard current == latest else { return }
                events = loaded
                next = page.nextBefore
                isLoaded = true
                problem = nil
                moreProblem = nil
            } catch {
                let message = model.report(error)
                guard current == latest else { return }
                problem = message
            }
        }.value
    }

    func loadMore(_ model: AppModel) async {
        guard let before = next else { return }
        let current = latest
        do {
            let page = try await api.history(before: before)
            guard current == latest, next == before else { return }
            events += page.events
            next = page.nextBefore
            moreProblem = nil
        } catch {
            guard current == latest else { return }
            moreProblem = model.report(error)
        }
    }
}

nonisolated struct HistoryDay: Identifiable, Equatable {
    let day: LocalDate
    var events: [StockEvent]

    var id: LocalDate { day }

    /// Keeps the order of the events, newest first.
    static func days(of events: [StockEvent], calendar: Calendar = .current) -> [HistoryDay] {
        var days: [HistoryDay] = []
        for event in events {
            let day = LocalDate(event.createdAt, calendar: calendar)
            if days.last?.day == day {
                days[days.count - 1].events.append(event)
            } else {
                days.append(HistoryDay(day: day, events: [event]))
            }
        }
        return days
    }

    func title(now: Date = .now) -> String {
        if day == LocalDate(now) { return String(localized: .historyToday) }
        if day == LocalDate(now.addingTimeInterval(-86_400)) { return String(localized: .historyYesterday) }
        let format = Date.FormatStyle.dateTime.weekday().day().month()
        return day.date.formatted(day.year == LocalDate(now).year ? format : format.year())
    }
}

nonisolated extension StockEvent {
    var isUndone: Bool { undoneBy != nil }
    var canBeUndone: Bool { type != .undo && type != .other && !isUndone && !parentDeleted }
}

private extension StockEvent.Kind {
    var symbol: String {
        switch self {
        case .add: "plus"
        case .use: "minus"
        case .discard: "trash"
        case .move: "arrow.right"
        case .setExpiry: "calendar"
        case .setWeight: "scalemass"
        case .setLeft: "circle.bottomhalf.filled"
        case .correct: "number"
        case .undo: "arrow.uturn.backward"
        case .other: "pencil"
        }
    }
}

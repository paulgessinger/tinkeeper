import SwiftUI

/// All products waiting to be sorted out. Works on its own in a sheet.
struct InboxView: View {
    @State private var model: SortingModel
    @State private var path: [String] = []
    @State private var discarded: SortEntry?
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss

    init(api: any TinkeeperAPI, local: LocalStore? = nil) {
        _model = State(initialValue: SortingModel(api: api, photos: PackagePhotos(directory: local?.photos)))
    }

    var body: some View {
        NavigationStack(path: $path) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .skeleton(isLoading: model.phase == .loading) { InboxSkeleton() }
                .background(Theme.background)
                .navigationTitle(.sortTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(.commonClose, systemImage: "xmark") { dismiss() }
                    }
                }
                .navigationDestination(for: String.self) { id in
                    if let entry = model.entries.first(where: { $0.id == id }) {
                        SortEntryView(entry: entry, model: model) { path = [] }
                    }
                }
        }
        .task { await model.load() }
        // There is no undo for the inbox.
        .confirmationDialog(
            .sortDiscardQuestion, isPresented: Binding { discarded != nil } set: { if !$0 { discarded = nil } },
            titleVisibility: .visible, presenting: discarded
        ) { entry in
            Button(.sortDiscard, role: .destructive) {
                Task { if await !model.discard(entry) { problem = entry.message } }
            }
        } message: { entry in
            Text(.sortDiscardHintNamed(product: entry.title))
        }
        .alert(.sortNotDiscarded, isPresented: Binding { problem != nil } set: { if !$0 { problem = nil } }) {
            Button(.commonOk, role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .loading:
            Color.clear
        case let .failed(message):
            LoadFailed(message: message) { await model.load() }
        case .ready where model.waiting.isEmpty:
            ContentUnavailableView(
                .sortEmpty, systemImage: "checkmark.circle",
                description: Text(.sortEmptyHint))
        case .ready:
            List(model.waiting) { entry in
                NavigationLink(value: entry.id) {
                    HStack(spacing: 12) {
                        if let photo = model.photo(of: entry) {
                            PhotoView(photo: photo).frame(width: 40, height: 48).clipShape(.rect(cornerRadius: 8))
                                .accessibilityHidden(true)
                        } else {
                            PackageView(
                                shape: entry.details.shape ?? .other, look: entry.details.look, productId: entry.newProductId)
                                .frame(width: 40, height: 44, alignment: .bottom)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.title).font(.callout.weight(.semibold)).foregroundStyle(Theme.ink)
                            Text(subtitle(entry)).font(.subheadline).foregroundStyle(Theme.secondary)
                        }
                    }
                }
                .listRowBackground(Theme.background)
                .swipeActions(edge: .trailing) {
                    Button(.sortDiscard, systemImage: "trash") { discarded = entry }.tint(.red)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .pullToRefresh { await model.load() }
        }
    }

    private func subtitle(_ entry: SortEntry) -> String {
        // Everything in this list comes from the inbox.
        guard let item = entry.items.first else { return "" }
        let date = item.createdAt.formatted(.dateTime.day().month(.abbreviated))
        if item.userName.isEmpty {
            return String(localized: entry.scans == 1
                ? .sortScannedOnceHere(date: date) : .sortScannedTimesHere(count: entry.scans, date: date))
        }
        return String(localized: entry.scans == 1
            ? .sortScannedOnce(user: item.userName, date: date)
            : .sortScannedTimes(count: entry.scans, user: item.userName, date: date))
    }
}

/// The products waiting before they have loaded.
private struct InboxSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<6, id: \.self) { index in
                HStack(spacing: 12) {
                    SkeletonBlock(30, 44).frame(width: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        SkeletonLine([170, 130, 200][index % 3], .callout)
                        SkeletonLine(150, .subheadline)
                    }
                }
                .padding(.vertical, 11)
                Rectangle().fill(Theme.fill).frame(height: 1).padding(.leading, 52)
            }
        }
        .padding(.leading, 20)
        .skeletonPulse()
    }
}

/// Goes through the products one after the other, at the end of a scan session.
struct SortingFlow: View {
    let model: SortingModel
    /// Nothing is left, or the user closed it.
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            SortingSteps(model: model, onFinished: onClose)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(.commonClose, systemImage: "xmark", action: onClose)
                            .disabled(model.current?.isSaving == true)
                    }
                }
        }
        // Closing leaves the rest waiting, so it should not happen by accident.
        .interactiveDismissDisabled()
    }
}

/// The forms of a ``SortingModel`` one after the other, as a page of a sheet.
struct SortingSteps: View {
    let model: SortingModel
    let onFinished: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch model.phase {
            case .loading: ScrollView { SortEntrySkeleton() }.scrollDisabled(true).background(Theme.background)
            case let .failed(message): LoadFailed(message: message) { await model.load() }
            case .ready:
                if let entry = model.current {
                    SortEntryView(entry: entry, model: model, position: position) {
                        if model.current == nil { onFinished() }
                    }
                    .id(entry.id)
                    .transition(reduceMotion ? .opacity : .push(from: .trailing))
                }
            }
        }
        .animation(reduceMotion ? nil : .snappy, value: model.current?.id)
        .task {
            await model.load()
            if model.phase == .ready, model.current == nil { onFinished() }
        }
    }

    private var position: String? {
        guard model.entries.count > 1, let index = model.entries.firstIndex(where: { $0 === model.current }) else { return nil }
        return String(localized: .sortPosition(number: index + 1, count: model.entries.count))
    }
}

private struct LoadFailed: View {
    let message: String
    let load: () async -> Void

    var body: some View {
        ContentUnavailableView {
            Label(.commonLoadFailed, systemImage: "wifi.exclamationmark")
        } description: {
            Text(message)
        } actions: {
            Button(.commonTryAgain) { Task { await load() } }.buttonStyle(PillStyle(kind: .tint, height: 44))
        }
    }
}

#if DEBUG
#Preview { InboxView(api: ExampleAPI()) }
#endif

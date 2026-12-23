import SwiftUI

/// All products waiting to be sorted out. Works on its own in a sheet.
struct InboxView: View {
    @State private var model: SortingModel
    @State private var path: [String] = []
    @State private var discarded: SortEntry?
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss

    init(api: any TinkeeperAPI) {
        _model = State(initialValue: SortingModel(api: api))
    }

    var body: some View {
        NavigationStack(path: $path) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.background)
                .navigationTitle("To sort out")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark") { dismiss() }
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
            "Discard this product?", isPresented: Binding { discarded != nil } set: { if !$0 { discarded = nil } },
            titleVisibility: .visible, presenting: discarded
        ) { entry in
            Button("Discard", role: .destructive) {
                Task { if await !model.discard(entry) { problem = entry.message } }
            }
        } message: { entry in
            Text("“\(entry.title)” is removed from the inbox and not added to the stock.")
        }
        .alert("Not discarded", isPresented: Binding { problem != nil } set: { if !$0 { problem = nil } }) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .loading:
            ProgressView()
        case let .failed(message):
            LoadFailed(message: message) { await model.load() }
        case .ready where model.waiting.isEmpty:
            ContentUnavailableView(
                "Nothing to sort out", systemImage: "checkmark.circle",
                description: Text("Unknown products you scan wait here."))
        case .ready:
            List(model.waiting) { entry in
                NavigationLink(value: entry.id) {
                    HStack(spacing: 12) {
                        PackageView(shape: entry.details.shape ?? .other, productId: entry.newProductId)
                            .frame(width: 40, height: 44, alignment: .bottom)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.title).font(.callout.weight(.semibold)).foregroundStyle(Theme.ink)
                            Text(subtitle(entry)).font(.subheadline).foregroundStyle(Theme.secondary)
                        }
                    }
                }
                .listRowBackground(Theme.background)
                .swipeActions(edge: .trailing) {
                    Button("Discard", systemImage: "trash") { discarded = entry }.tint(.red)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .pullToRefresh { await model.load() }
        }
    }

    private func subtitle(_ entry: SortEntry) -> String {
        let scans = entry.scans == 1 ? "Scanned once" : "Scanned \(entry.scans) times"
        guard let item = entry.items.first else { return scans }
        return "\(scans) by \(item.userName), \(item.createdAt.formatted(.dateTime.day().month(.abbreviated)))"
    }
}

/// Goes through the products one after the other, at the end of a scan session.
struct SortingFlow: View {
    let model: SortingModel
    /// Nothing is left, or the user closed it.
    let onClose: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            Group {
                switch model.phase {
                case .loading: ProgressView()
                case let .failed(message): LoadFailed(message: message) { await model.load() }
                case .ready:
                    if let entry = model.current {
                        SortEntryView(entry: entry, model: model, position: position) {
                            if model.current == nil { onClose() }
                        }
                        .id(entry.id)
                        .transition(reduceMotion ? .opacity : .push(from: .trailing))
                    }
                }
            }
            .animation(.snappy, value: model.current?.id)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark", action: onClose)
                }
            }
        }
        // Closing leaves the rest waiting, so it should not happen by accident.
        .interactiveDismissDisabled()
        .task {
            await model.load()
            if model.phase == .ready, model.current == nil { onClose() }
        }
    }

    private var position: String? {
        guard model.entries.count > 1, let index = model.entries.firstIndex(where: { $0 === model.current }) else { return nil }
        return "\(index + 1) of \(model.entries.count)"
    }
}

private struct LoadFailed: View {
    let message: String
    let load: () async -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Could not load", systemImage: "wifi.exclamationmark")
        } description: {
            Text(message)
        } actions: {
            Button("Try again") { Task { await load() } }.buttonStyle(PillStyle(kind: .tint, height: 44))
        }
    }
}

#if DEBUG
#Preview { InboxView(api: ExampleAPI()) }
#endif

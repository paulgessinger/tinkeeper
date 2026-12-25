import SwiftUI

/// Adding, renaming and deleting locations.
struct LocationsView: View {
    let api: any TinkeeperAPI

    private struct Draft: Identifiable {
        let id: UUID
        /// Empty for a new one.
        let oldName: String
    }

    @Environment(AppModel.self) private var model
    @State private var page = PageLoader<Stock>()
    @State private var draft: Draft?
    @State private var problem: String?

    private var locations: [Location] { page.value?.locations ?? [] }
    private var isLoading: Bool { page.value == nil && page.problem == nil }

    var body: some View {
        List {
            if let notice = model.notice(page.notice) {
                Section {
                    PageNoticeView(notice: notice) { await refresh() }
                        // It has a margin of its own.
                        .listRowInsets(.init(top: 0, leading: -20, bottom: 0, trailing: -20))
                        .listRowBackground(Color.clear)
                }
                .listSectionSpacing(.compact)
            }
            Section {
                if isLoading { SkeletonRows(count: 4, hasSecondLine: false) }
                ForEach(locations) { location in
                    Button { draft = Draft(id: location.id, oldName: location.name) } label: {
                        Text(location.name)
                            .foregroundStyle(Theme.ink)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(.rect)
                    }
                    .accessibilityHint(.locationRename)
                    .swipeActions {
                        // Nothing can be put in without any location.
                        if locations.count > 1 {
                            Button(.deleteAction, systemImage: "trash", role: .destructive) { delete(location) }
                                // Or it has the green of the app.
                                .tint(.red)
                        }
                    }
                }
            } footer: {
                if !locations.isEmpty { Text(.locationHint) }
            }
        }
        .navigationTitle(.locationsTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button(.locationAdd, systemImage: "plus") { draft = Draft(id: UUID(), oldName: "") }
        }
        .pullToRefresh { await refresh() }
        .task(id: model.stockRevision) { await load() }
        .sheet(item: $draft) { draft in
            LocationSheet(oldName: draft.oldName) { await save(Location(id: draft.id, name: $0), over: draft.oldName) }
        }
        .alert(
            .locationNotDeleted, isPresented: Binding { problem != nil } set: { if !$0 { problem = nil } },
            presenting: problem
        ) { _ in
            Button(.commonOk) {}
        } message: {
            Text($0)
        }
    }

    private func refresh() async {
        await model.sync()
        await load()
    }

    private func load() async {
        await page.load(model) { try await api.stock() }
    }

    private func save(_ location: Location, over oldName: String) async -> FormOutcome {
        do {
            if oldName.isEmpty {
                _ = try await api.createLocation(location)
            } else {
                try await api.renameLocation(location)
            }
        } catch {
            return model.report(error).map(FormOutcome.failed) ?? .ignored
        }
        await changed()
        return .saved
    }

    private func delete(_ location: Location) {
        Task {
            do {
                try await api.deleteLocation(location.id)
            } catch {
                problem = model.report(error)
            }
            await changed()
        }
    }

    private func changed() async {
        model.stockChanged()
        await load()
    }
}

private struct LocationSheet: View {
    let oldName: String
    let save: (String) async -> FormOutcome

    @State private var name: String
    @FocusState private var isFocused: Bool

    init(oldName: String, save: @escaping (String) async -> FormOutcome) {
        self.oldName = oldName
        self.save = save
        _name = State(initialValue: oldName)
    }

    var body: some View {
        FormSheet(
            title: oldName.isEmpty ? .locationNew : .locationRename, saveTitle: .commonSave,
            canSave: !name.trimmed.isEmpty && name.trimmed != oldName, save: { await save(name.trimmed) }
        ) {
            TextField(.fieldName, text: $name, prompt: Text(.locationExample)).focused($isFocused)
        }
        .presentationDetents([.medium])
        .onAppear { isFocused = true }
    }
}

import SwiftUI

/// Changes made here that the server refused later, with what can still be done about each of them.
struct RefusedChangesView: View {
    let syncing: Syncing
    /// Something waits to be sorted out again, on the page for that.
    var onSortOut: () -> Void = {}

    /// An item to take instead, once it is known which there are.
    private struct Choice: Identifiable {
        let change: RefusedChange
        let removal: Removal
        let detail: ParentDetail
        let locations: [Location]
        var id: UUID { change.id }
    }

    @Environment(AppModel.self) private var model
    @Environment(StockChanges.self) private var changes
    @Environment(\.dismiss) private var dismiss
    @State private var choice: Choice?
    @State private var problem: String?
    @State private var isBusy = false
    /// Those that were in the list when somebody was asked
    @State private var toForget: [RefusedChange] = []

    private var refused: [RefusedChange] { syncing.state.refused }

    var body: some View {
        NavigationStack {
            List {
                Text(.refusedHint)
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondary)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                if refused.count > 1 {
                    Button(.refusedForgetAll) { toForget = refused }
                        .buttonStyle(PillStyle(kind: .quiet))
                        .disabled(isBusy)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                ForEach(refused) { row($0) }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle(.refusedTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonClose, systemImage: "xmark") { dismiss() }
                }
            }
        }
        .sheet(item: $choice) { choice in
            LotChooserSheet(
                removal: choice.removal, products: choice.detail.products, locations: choice.locations
            ) { lot in
                self.choice = nil
                act {
                    if let result = try await syncing.api.perform(choice.change, with: lot) {
                        changes.confirm(result.event)
                    }
                }
            }
        }
        .confirmationDialog(
            .refusedForgetAllQuestion(count: toForget.count),
            isPresented: Binding { !toForget.isEmpty } set: { if !$0 { toForget = [] } }, titleVisibility: .visible,
            presenting: toForget
        ) { changes in
            Button(.refusedForgetAll, role: .destructive) { act { try await syncing.api.forget(changes) } }
        } message: { _ in
            Text(.refusedForgetAllHint)
        }
        .alert(.changeNothing, isPresented: Binding { problem != nil } set: { if !$0 { problem = nil } }) {
            Button(.commonOk, role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
        .onChange(of: refused.isEmpty) { _, isEmpty in if isEmpty { dismiss() } }
    }

    private func row(_ change: RefusedChange) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(change.title).font(.callout.weight(.semibold)).foregroundStyle(Theme.ink)
                Text(change.reason).font(.subheadline).foregroundStyle(Theme.attention)
                Text(StockText.moment(change.command.madeAt)).font(.subheadline).foregroundStyle(Theme.secondary)
            }
            .accessibilityElement(children: .combine)
            ChipLayout {
                if let removal = change.removal, change.parentId != nil {
                    Button(.refusedChoose) { choose(change, removal.kind) }.buttonStyle(PillStyle(kind: .tint))
                }
                if change.inboxItem != nil {
                    Button(.refusedSort) {
                        act {
                            try await syncing.api.sortOut(change)
                            model.stockChanged()
                            onSortOut()
                        }
                    }
                    .buttonStyle(PillStyle(kind: .tint))
                }
                Button(.refusedForget) { act { try await syncing.api.forget([change]) } }
                    .buttonStyle(PillStyle(kind: .quiet))
            }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .listRowBackground(Color.clear)
        .listRowSeparatorTint(Theme.hairline)
        .disabled(isBusy)
    }

    private func choose(_ change: RefusedChange, _ removal: Removal) {
        guard let parentId = change.parentId else { return }
        act {
            var detail = try await syncing.api.parent(parentId)
            if let amount = change.removal?.amount {
                for index in detail.products.indices {
                    let product = detail.products[index]
                    detail.products[index].lots.removeAll { lot in
                        lot.held(in: product).map { $0.unit != amount.unit || $0.value < amount.value } ?? true
                    }
                }
                guard detail.products.contains(where: { !$0.lots.isEmpty }) else {
                    return problem = String(localized: .refusedNoneHolds(amount: StockText.part(amount)))
                }
            }
            guard detail.products.contains(where: { !$0.lots.isEmpty }) else {
                return problem = String(localized: .stockNoneLeft)
            }
            choice = Choice(
                change: change, removal: removal, detail: detail, locations: try await syncing.api.stock().locations)
        }
    }

    private func act(_ body: @escaping () async throws -> Void) {
        guard !isBusy else { return }
        isBusy = true
        Task {
            do { try await body() } catch { problem = model.report(error) }
            await syncing.updateState()
            isBusy = false
        }
    }
}

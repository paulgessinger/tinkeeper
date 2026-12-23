import SwiftUI

struct ProductEditor: View {
    let api: any TinkeeperAPI
    let product: Product
    /// The one it has now. A new one starts with the same settings.
    let parent: ParentSummary?

    @Environment(AppModel.self) private var model
    @State private var draft: ProductDraft
    @State private var choosesParent = false

    init(api: any TinkeeperAPI, product: Product, parent: ParentSummary?) {
        self.api = api
        self.product = product
        self.parent = parent
        _draft = State(initialValue: ProductDraft(product))
    }

    var body: some View {
        FormSheet(title: .productEdit, saveTitle: .commonSave, canSave: draft.canSave, save: save) {
            Section {
                ProductFields(
                    details: $draft.details, productId: product.id, namePrompt: draft.parent.name, locked: draft.resets)
            } footer: {
                Text(.productNameHint(parent: draft.parent.name))
            }
            Section {
                Button { choosesParent = true } label: {
                    HStack(spacing: 8) {
                        Text(draft.parent.name).font(.body.weight(.semibold)).foregroundStyle(Theme.ink)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if case .new = draft.parent { Text(.productParentNew).foregroundStyle(Theme.secondary) }
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.secondary)
                            .accessibilityHidden(true)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint(.productParentHint)
            } header: {
                ParentProductLabel(title: StockText.parentLabel(of: [product])).textCase(nil)
            } footer: {
                if draft.movesToAnotherParent {
                    Text(.productParentMoves(parent: product.parent.name))
                }
            }
            if !draft.editedFields.isEmpty {
                Section {
                    ForEach(ProductDraft.editableFields.filter(draft.editedFields.contains), id: \.self) { field in
                        Toggle(field.title, isOn: Binding {
                            draft.resets.contains(field)
                        } set: { _ in
                            draft.toggleReset(field)
                        })
                    }
                } header: {
                    Text(.productReset)
                } footer: {
                    Text(.productResetHint)
                }
            }
        }
        .sheet(isPresented: $choosesParent) {
            ParentPicker(chosenId: draft.parent.id, search: api.parents(matching:), newName: newParentName) {
                draft.parent = .existing(ParentRef(id: $0.id, name: $0.name))
            } create: { name in
                guard let parent else { return }
                draft.parent = .new(ParentCreate(
                    id: UUID(), name: name, defaultLocationId: parent.defaultLocationId, minimum: nil,
                    asksForExpiry: parent.asksForExpiry))
            }
        }
    }

    /// Without anything typed, a copy of the product's own name.
    private func newParentName(_ query: String) -> String? {
        guard parent != nil else { return nil }
        let name = query.isEmpty ? draft.details.name.trimmed : query
        return name.isEmpty ? nil : name
    }

    private func save() async -> FormOutcome {
        do {
            if case let .new(request) = draft.parent { _ = try await api.createParent(request) }
            _ = try await api.updateProduct(product.id, draft.update)
            model.stockChanged()
            return .saved
        } catch {
            return model.report(error).map(FormOutcome.failed) ?? .ignored
        }
    }
}

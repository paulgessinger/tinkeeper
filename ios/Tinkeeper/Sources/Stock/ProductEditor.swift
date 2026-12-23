import SwiftUI

struct ProductEditor: View {
    let api: any TinkeeperAPI
    let product: Product

    @Environment(AppModel.self) private var model
    @State private var draft: ProductDraft

    init(api: any TinkeeperAPI, product: Product) {
        self.api = api
        self.product = product
        _draft = State(initialValue: ProductDraft(product))
    }

    var body: some View {
        FormSheet(title: .productEdit, saveTitle: .commonSave, canSave: draft.canSave, save: save) {
            Section {
                ProductFields(
                    details: $draft.details, productId: product.id, namePrompt: product.parent.name, locked: draft.resets)
            } footer: {
                Text(.productNameHint(parent: product.parent.name))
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
    }

    private func save() async -> FormOutcome {
        do {
            _ = try await api.updateProduct(product.id, draft.update)
            model.stockChanged()
            return .saved
        } catch {
            return model.report(error).map(FormOutcome.failed) ?? .ignored
        }
    }
}

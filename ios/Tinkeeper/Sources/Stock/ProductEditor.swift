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
        FormSheet(title: "Edit product", saveTitle: "Save", canSave: draft.canSave, save: save) {
            Section {
                ProductFields(
                    details: $draft.details, productId: product.id, namePrompt: product.parent.name, locked: draft.resets)
            } footer: {
                Text("Without a name it is shown as “\(product.parent.name)”.")
            }
            if !draft.editedFields.isEmpty {
                Section {
                    ForEach(ProductDraft.editableFields.filter(draft.editedFields.contains), id: \.self) { field in
                        Toggle(field.rawValue.capitalized, isOn: Binding {
                            draft.resets.contains(field)
                        } set: { _ in
                            draft.toggleReset(field)
                        })
                    }
                } header: {
                    Text("Go back to the product database")
                } footer: {
                    Text("These were changed by hand. What is switched on is replaced by what the database says, or left empty if it says nothing.")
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

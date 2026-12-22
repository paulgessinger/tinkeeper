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
        FormSheet(title: "Edit product", saveTitle: "Save", canSave: draft.isChanged, save: save) {
            Section {
                TextField("Name", text: $draft.name, prompt: Text(product.parent.name))
                    .disabled(draft.resets.contains(.name))
            } header: {
                Text("Name")
            } footer: {
                Text("Without a name it is shown as “\(product.parent.name)”.")
            }
            Section("Brand") {
                TextField("Brand", text: $draft.brand, prompt: Text("None"))
                    .disabled(draft.resets.contains(.brand))
            }
            Section("Size") {
                HStack {
                    TextField("Size", value: $draft.amount, format: .number, prompt: Text("Unknown"))
                        .keyboardType(.decimalPad)
                    Picker("Unit", selection: $draft.unit) {
                        ForEach(ProductDraft.SizeUnit.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    .labelsHidden()
                }
                .disabled(draft.resets.contains(.size))
            }
            Section("Shape") {
                shapes.disabled(draft.resets.contains(.shape))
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

    private var shapes: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 68), spacing: 4)], spacing: 4) {
            ForEach(PackageShape.allCases, id: \.self) { shape in
                let isOn = draft.shape == shape
                let art = PackageArt(shape: shape, productId: product.id)
                Button {
                    draft.shape = shape
                } label: {
                    VStack(spacing: 6) {
                        PackageDrawing(art: art, scale: art.scale(filling: CGSize(width: 50, height: 42), limit: 1.3))
                            .frame(height: 42, alignment: .bottom)
                        Text(shape.rawValue.capitalized).font(.caption.weight(isOn ? .semibold : .regular))
                    }
                    .foregroundStyle(Theme.ink)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(isOn ? Theme.tint.opacity(0.14) : .clear, in: .rect(cornerRadius: 12))
                    .overlay {
                        if isOn { RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.tint, lineWidth: 2) }
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isOn ? .isSelected : [])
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

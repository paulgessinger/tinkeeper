import SwiftUI

/// "Parent product" with a button that explains it. Nobody knows the term before, so every page that uses it says
/// what it means.
struct ParentProductLabel: View {
    var title = LocalizedStringResource.parentProduct
    @State private var isExplaining = false

    var body: some View {
        Button { isExplaining = true } label: {
            HStack(spacing: 5) {
                Text(title).multilineTextAlignment(.leading)
                Image(systemName: "info.circle").foregroundStyle(Theme.tint)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Theme.secondary)
            .padding(.vertical, 10)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.vertical, -10)
        .accessibilityLabel(title)
        .accessibilityHint(.parentExplainHint)
        .popover(isPresented: $isExplaining) {
            Explanation().presentationCompactAdaptation(.popover)
        }
    }

    private struct Explanation: View {
        private static let products: [(name: LocalizedStringResource, shape: PackageShape, id: UUID)] = [
            (.parentExplainProduct, .tin, UUID(uuidString: "00000000-0000-0000-0000-000000000001")!),
            (.parentExplainProductOther, .tin, UUID(uuidString: "00000000-0000-0000-0000-000000000003")!),
        ]

        var body: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(.parentExplainTitle).font(.headline).accessibilityAddTraits(.isHeader)
                    Text(.parentExplanation)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(.parentNameExample).font(.wide(.headline))
                        ForEach(Self.products, id: \.id) { product in
                            HStack(spacing: 10) {
                                PackageView(shape: product.shape, productId: product.id)
                                Text(product.name).font(.subheadline)
                            }
                            .padding(.leading, 12)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.fill, in: .rect(cornerRadius: 14))
                    Text(.parentExplainSettings)
                }
                .font(.callout)
                .foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .padding(18)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: 320)
        }
    }
}

/// Finds a parent product, or starts a new one.
struct ParentPicker: View {
    let chosenId: UUID?
    let search: (String) async throws -> [ParentSummary]
    /// The name for a new one, given what was typed. Nil if there is none to offer.
    let newName: (String) -> String?
    let choose: (ParentSummary) -> Void
    let create: (String) -> Void

    @State private var query = ""
    @State private var results: [ParentSummary]?
    @State private var failure: String?
    @State private var attempt = 0
    @Environment(\.dismiss) private var dismiss

    /// Names are unique, so one that exists can only be chosen.
    private var offeredName: String? {
        newName(query.trimmed).flatMap { name in
            results?.contains { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame } == true ? nil : name
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if query.trimmed.isEmpty {
                    Text(.parentExplanation).font(.subheadline).foregroundStyle(Theme.secondary)
                }
                if let offeredName {
                    Button {
                        create(offeredName)
                        dismiss()
                    } label: {
                        Label(offeredName.isEmpty ? .sortNewParent : .sortNameNew(name: offeredName), systemImage: "plus")
                            .font(.body.weight(.semibold)).foregroundStyle(Theme.tint).frame(minHeight: 32)
                    }
                }
                if let failure {
                    VStack(alignment: .leading) {
                        Text(failure).foregroundStyle(Theme.attention)
                        Button(.commonTryAgain) { attempt += 1 }.buttonStyle(PillStyle())
                    }
                }
                ForEach(results ?? []) { row($0) }
            }
            .listStyle(.plain)
            .overlay { if results == nil, failure == nil { ProgressView() } }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: .parentNameExample)
            .navigationTitle(.parentProduct)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel, systemImage: "xmark") { dismiss() }
                }
            }
            .task(id: "\(attempt) \(query)") {
                if results != nil, (try? await Task.sleep(for: .milliseconds(200))) == nil { return }
                do {
                    let found = try await search(query.trimmed)
                    if !Task.isCancelled { (results, failure) = (found, nil) }
                } catch {
                    if !Task.isCancelled { failure = error.localizedDescription }
                }
            }
        }
    }

    private func row(_ parent: ParentSummary) -> some View {
        Button {
            choose(parent)
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(parent.name).font(.body.weight(.semibold)).foregroundStyle(Theme.ink)
                    Text(.countAtHome(count: parent.count)).font(.subheadline).foregroundStyle(Theme.secondary)
                }
                Spacer()
                if parent.id == chosenId { Image(systemName: "checkmark").foregroundStyle(Theme.tint) }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(parent.id == chosenId ? .isSelected : [])
    }
}

#if DEBUG
#Preview { ParentProductLabel() }
#endif

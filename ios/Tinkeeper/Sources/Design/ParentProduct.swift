import SwiftUI

/// "Parent product" with a button that explains it. Nobody knows the term before, so every page that uses it says
/// what it means.
struct ParentProductLabel: View {
    static let explanation =
        "What it is, regardless of the brand, such as “Canned tomatoes”. Its products can stand in for each other and are counted together."

    var title = "Parent product"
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
        .accessibilityHint("Explains what a parent product is")
        .popover(isPresented: $isExplaining) {
            Explanation().presentationCompactAdaptation(.popover)
        }
    }

    private struct Explanation: View {
        private static let products: [(name: String, shape: PackageShape, id: UUID)] = [
            ("Mutti Peeled tomatoes, 400 g", .tin, UUID(uuidString: "00000000-0000-0000-0000-000000000001")!),
            ("Cirio Chopped tomatoes, 400 g", .tin, UUID(uuidString: "00000000-0000-0000-0000-000000000003")!),
        ]

        var body: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("What is a parent product?").font(.headline).accessibilityAddTraits(.isHeader)
                    Text(ParentProductLabel.explanation)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Canned tomatoes").font(.wide(.headline))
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
                    Text("The minimum, the usual place and whether to ask for expiry dates are set for the parent product. Barcodes belong to its products.")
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

/// "Part of Olive oil ›", which leads to the page of the parent product.
struct PartOfLabel: View {
    let parent: String

    var body: some View {
        let name = Text(parent).fontWeight(.semibold).foregroundStyle(Theme.tint)
        let arrow = Text(Image(systemName: "chevron.right")).font(.caption2.weight(.bold)).foregroundStyle(Theme.tint)
        Text("Part of \(name) \(arrow)")
            .font(.subheadline)
            .foregroundStyle(Theme.secondary)
            .multilineTextAlignment(.leading)
            .accessibilityLabel("Part of \(parent)")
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
                    Text(ParentProductLabel.explanation).font(.subheadline).foregroundStyle(Theme.secondary)
                }
                if let offeredName {
                    Button {
                        create(offeredName)
                        dismiss()
                    } label: {
                        Label(offeredName.isEmpty ? "New parent product" : "New: “\(offeredName)”", systemImage: "plus")
                            .font(.body.weight(.semibold)).foregroundStyle(Theme.tint).frame(minHeight: 32)
                    }
                }
                if let failure {
                    VStack(alignment: .leading) {
                        Text(failure).foregroundStyle(Theme.attention)
                        Button("Try again") { attempt += 1 }.buttonStyle(PillStyle())
                    }
                }
                ForEach(results ?? []) { row($0) }
            }
            .listStyle(.plain)
            .overlay { if results == nil, failure == nil { ProgressView() } }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Canned tomatoes")
            .navigationTitle("Parent product")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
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
                    Text(StockText.atHome(parent)).font(.subheadline).foregroundStyle(Theme.secondary)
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

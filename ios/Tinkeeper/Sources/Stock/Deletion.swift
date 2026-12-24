import SwiftUI

/// A parent product or a product that is to be deleted.
nonisolated struct Deletable: Hashable, Identifiable {
    let id: UUID
    let name: String
    /// Items at home. It can only be deleted without any.
    let count: Int
    /// How many products go with a parent product. Nil for a product.
    let productCount: Int?

    init(_ parent: ParentSummary) {
        self.init(id: parent.id, name: parent.name, count: parent.count, productCount: parent.productCount)
    }

    init(_ product: Product) {
        self.init(id: product.id, name: StockText.title(of: product), count: product.count, productCount: nil)
    }

    private init(id: UUID, name: String, count: Int, productCount: Int?) {
        self.id = id
        self.name = name
        self.count = count
        self.productCount = productCount
    }

    var isParent: Bool { productCount != nil }

    /// With the products that go with parent products.
    static func total(of items: [Deletable]) -> Int { items.reduce(0) { $0 + 1 + ($1.productCount ?? 0) } }
}

/// What was not deleted, and why.
nonisolated struct DeletionFailure: Equatable {
    let item: Deletable
    let reason: String
    /// The answer did not come back, so it may be gone after all.
    var isUnsure = false
}

/// The question before deleting, or why something stays.
nonisolated enum DeletionPrompt: Equatable {
    /// `keepsOthers` if more was chosen, which is still at home.
    case question([Deletable], keepsOthers: Bool)
    case atHome([Deletable])
    case failed([DeletionFailure])

    private static let namesInQuestion = 10

    /// What is at home cannot be deleted, which is said instead of asking.
    init?(for items: [Deletable]) {
        guard !items.isEmpty else { return nil }
        let free = items.filter { $0.count == 0 }
        self = free.isEmpty ? .atHome(items) : .question(free, keepsOthers: free.count < items.count)
    }

    var title: String {
        switch self {
        case let .question(items, _):
            guard let item = items.first, items.count == 1 else {
                return String(localized: .deleteSeveralQuestion(count: Deletable.total(of: items)))
            }
            return String(localized: item.isParent
                ? .deleteParentQuestion(parent: item.name) : .deleteProductQuestion(product: item.name))
        case let .atHome(items):
            guard let item = items.first, items.count == 1 else { return String(localized: .deleteSeveralNotYet) }
            return String(localized: .deleteNotYet(name: item.name))
        case let .failed(failures):
            guard let failure = failures.first, failures.count == 1 else { return String(localized: .deleteFailedSeveral) }
            return String(localized: .deleteFailed(name: failure.item.name))
        }
    }

    var message: String {
        let lines: [String] = switch self {
        case let .question(items, keepsOthers):
            (Self.explanation(items) + (keepsOthers ? [.deleteOthersStay] : [])).map { String(localized: $0) }
        case let .atHome(items):
            [String(localized: items.count == 1 ? .deleteAtHome(count: items[0].count) : .deleteAtHomeHint)]
        case let .failed(failures): Self.reasons(for: failures)
        }
        return lines.joined(separator: "\n\n")
    }

    private static func explanation(_ items: [Deletable]) -> [LocalizedStringResource] {
        if let item = items.first, items.count == 1 {
            return [item.productCount.map { $0 > 0 ? .deleteWithProducts(count: $0) : .deleteHint } ?? .deleteHint]
        }
        let parents = items.filter(\.isParent), products = items.filter { !$0.isParent }
        return (parents.isEmpty ? [] : [.deleteParents(names: names(of: parents))])
            + (products.isEmpty ? [] : [.deleteProducts(names: names(of: products))]) + [.deleteHint]
    }

    private static func names(of items: [Deletable]) -> String {
        let more = items.count - namesInQuestion
        guard more > 1 else { return joined(items) }
        return String(localized: .deleteNamesMore(count: more, names: joined(Array(items.prefix(namesInQuestion)))))
    }

    /// Not with commas, as there is one before the size.
    private static func joined(_ items: [Deletable]) -> String { items.map(\.name).joined(separator: "; ") }

    /// All names, as nothing else says exactly what is left. Those with the same reason together.
    private static func reasons(for failures: [DeletionFailure]) -> [String] {
        var reasons: [String] = []
        for failure in failures where !reasons.contains(failure.reason) { reasons.append(failure.reason) }
        // The title has the name of a single one.
        let lines = failures.count == 1 ? reasons : reasons.map { reason in
            let names = joined(failures.filter { $0.reason == reason }.map(\.item))
            return String(localized: .deleteFailedReason(names: names, reason: reason))
        }
        return lines + failures.filter(\.isUnsure).map { String(localized: .deleteMaybeDone(name: $0.item.name)) }
    }
}

/// Keeps the text while the alert goes.
nonisolated struct DeletionDialog {
    private(set) var prompt: DeletionPrompt?
    var isShown = false

    mutating func ask(_ items: [Deletable]) { show(DeletionPrompt(for: items)) }

    mutating func show(_ prompt: DeletionPrompt?) {
        guard let prompt else { return }
        self.prompt = prompt
        isShown = true
    }
}

extension View {
    /// Asks before something is deleted, does it, and says what could not be deleted. `onDeleted` gets the rest.
    func deletes(_ dialog: Binding<DeletionDialog>, onDeleted: @escaping ([Deletable]) -> Void = { _ in }) -> some View {
        modifier(DeletionAlert(dialog: dialog, onDeleted: onDeleted))
    }
}

private struct DeletionAlert: ViewModifier {
    @Binding var dialog: DeletionDialog
    let onDeleted: ([Deletable]) -> Void
    @Environment(StockChanges.self) private var changes

    func body(content: Content) -> some View {
        content.alert(
            Text(verbatim: dialog.prompt?.title ?? ""), isPresented: $dialog.isShown, presenting: dialog.prompt
        ) { prompt in
            if case let .question(items, _) = prompt {
                Button(.deleteAction, role: .destructive) { delete(items) }
                Button(.commonCancel, role: .cancel) {}
            } else {
                Button(.commonOk, role: .cancel) {}
            }
        } message: { prompt in
            Text(verbatim: prompt.message)
        }
    }

    private func delete(_ items: [Deletable]) {
        Task {
            guard let failures = await changes.delete(items) else { return }
            let left = Set(failures.map(\.item))
            onDeleted(items.filter { !left.contains($0) })
            if !failures.isEmpty { dialog.show(.failed(failures)) }
        }
    }
}

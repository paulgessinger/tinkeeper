import SwiftUI

/// Sends stock changes one at a time and remembers the last one for the confirmation.
@Observable
final class StockChanges {
    enum Outcome: Equatable {
        case done
        /// It may have arrived. Send the same request again, with the same id.
        case unsure(String)
        case refused(String)
        /// Signed out, or another change was still being sent.
        case ignored
    }

    struct Confirmation: Equatable, Identifiable {
        let id: UUID
        let text: String
        /// Nil after an undo, which cannot itself be undone.
        let undoes: UUID?
    }

    struct Problem {
        /// Nil for the usual one.
        var title: String?
        let message: String
        /// Nil if sending it again would not help.
        let request: EventRequest?
    }

    private(set) var isSending = false
    /// For long enough to say so.
    private(set) var isDeleting = false
    var confirmation: Confirmation?
    /// Of a change made with ``perform(_:)``, or of deleting. Shown wherever the user is by then.
    var problem: Problem?
    /// From here, since the app was opened. Their pages close.
    private(set) var deletedParents: Set<UUID> = []
    private(set) var deletedProducts: Set<UUID> = []

    private let api: any TinkeeperAPI
    private let model: AppModel

    init(api: any TinkeeperAPI, model: AppModel) {
        self.api = api
        self.model = model
    }

    /// For pages without their own place for errors.
    func perform(_ request: EventRequest) {
        Task {
            switch await send(request) {
            case .done, .ignored: break
            case let .unsure(message): problem = Problem(message: message, request: request)
            case let .refused(message): problem = Problem(message: message, request: nil)
            }
        }
    }

    /// Something could not even be tried.
    func fail(_ message: String) { problem = Problem(message: message, request: nil) }

    func undo(_ eventId: UUID) {
        perform(.undo(id: UUID(), eventId: eventId))
    }

    func send(_ request: EventRequest) async -> Outcome {
        guard !isSending else { return .ignored }
        isSending = true
        defer { isSending = false }
        do {
            confirm(try await api.send(request).event)
            return .done
        } catch {
            guard let message = model.report(error) else { return .ignored }
            guard case .rejected = error as? APIError else { return .unsure(message) }
            // What is on the screen is out of date, for example after `not_enough_stock`.
            model.stockChanged()
            return .refused(message)
        }
    }

    /// One after the other, and all of them even if some are refused. Reports and returns what may still be there,
    /// or nil if that does not matter any more.
    @discardableResult func delete(_ items: [Deletable]) async -> [DeletionFailure]? {
        guard !isSending else { return nil }
        isSending = true
        let isSlow = Task {
            try await Task.sleep(for: .milliseconds(500))
            isDeleting = true
        }
        defer {
            isSlow.cancel()
            (isSending, isDeleting) = (false, false)
        }
        var deleted: [Deletable] = [], failures: [DeletionFailure] = []
        for (index, item) in items.enumerated() {
            do {
                try await delete(item)
                deleted.append(item)
            } catch {
                let isUnsure = (error as? APIError)?.isUnsure == true
                guard let reason = model.report(error) else { return nil }
                failures.append(DeletionFailure(item: item, reason: reason, isUnsure: isUnsure))
                guard isUnsure else { continue }
                // Each of the others would only take as long to fail.
                failures += items[(index + 1)...].map { DeletionFailure(item: $0, reason: reason) }
                break
            }
        }
        if !deleted.isEmpty { forget(deleted) }
        // Also if something was refused, as then the page is out of date.
        model.stockChanged()
        if !failures.isEmpty {
            let prompt = DeletionPrompt.failed(failures)
            problem = Problem(title: prompt.title, message: prompt.message, request: nil)
        }
        return failures
    }

    private func delete(_ item: Deletable) async throws {
        func send() async throws {
            if let productCount = item.productCount {
                try await api.deleteParent(item.id, productCount: productCount)
            } else {
                try await api.deleteProduct(item.id)
            }
        }
        do {
            try await send()
        } catch let error as APIError where error.isUnsure {
            // It may have arrived. Sending it again does no harm.
            try await send()
        }
    }

    private func forget(_ items: [Deletable]) {
        let parents = Set(items.filter(\.isParent).map(\.id)), products = Set(items.filter { !$0.isParent }.map(\.id))
        deletedParents.formUnion(parents)
        deletedProducts.formUnion(products)
        // Instead of an offer to undo a change of what is gone.
        confirmation = Confirmation(
            id: UUID(),
            text: String(localized: items.count == 1
                ? .deleteDone(name: items[0].name) : .deleteDoneSeveral(count: Deletable.total(of: items))),
            undoes: nil)
    }

    /// The server has not deleted these after all.
    func bringBack(_ refused: [RefusedChange]) {
        for content in refused.map(\.command.content) {
            if content.type == .deleteParent, let id = content.parentId { deletedParents.remove(id) }
            if content.type == .deleteProduct, let id = content.productId { deletedProducts.remove(id) }
        }
    }

    /// Whether to offer it. The history does not say if only a product was deleted, but what was deleted here is known.
    func canUndo(_ event: StockEvent) -> Bool {
        event.canBeUndone && hasPage(event) && !deletedProducts.contains(event.productId)
    }

    /// Whether the parent product of this change can be opened.
    func hasPage(_ event: StockEvent) -> Bool { !event.parentDeleted && !deletedParents.contains(event.parent.id) }

    /// The server has stored it, also if it was not sent from here.
    func confirm(_ event: StockEvent) {
        confirmation = Confirmation(
            id: event.id, text: StockText.sentence(for: event), undoes: event.type == .undo ? nil : event.id)
        model.stockChanged()
    }

    /// The user gave up on a change that may have arrived, so look at what is there.
    func giveUp() {
        problem = nil
        model.stockChanged()
    }
}

extension View {
    /// Reports what went wrong with changes made by ``StockChanges/perform(_:)``. Not enabled while something
    /// covers this view, as only what is on top can show it.
    func stockChangeProblem(_ changes: StockChanges, isEnabled: Bool = true) -> some View {
        alert(
            Text(verbatim: changes.problem?.title
                ?? String(localized: changes.problem?.request == nil ? .changeNothing : .changeNotSaved)),
            isPresented: Binding { isEnabled && changes.problem != nil } set: { if !$0 { changes.problem = nil } },
            presenting: changes.problem
        ) { problem in
            if let request = problem.request {
                Button(.commonTryAgain) { changes.perform(request) }
                Button(.commonCancel, role: .cancel) { changes.giveUp() }
            } else {
                Button(.commonOk, role: .cancel) {}
            }
        } message: { problem in
            Text(problem.message)
        }
    }
}

/// Says what was just changed and offers to undo it, for a few seconds.
struct ChangeConfirmation: View {
    @Environment(StockChanges.self) private var changes
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        ZStack {
            if changes.isDeleting {
                HStack(spacing: 12) {
                    ProgressView()
                    Text(.deleteRunning).font(.subheadline.weight(.medium))
                }
                .padding(.horizontal, 20)
                .frame(minHeight: 52)
                .glassEffect(.regular, in: .capsule)
                .padding(.bottom, 8)
                .accessibilityElement(children: .combine)
                .transition(.opacity)
            } else if let confirmation = changes.confirmation {
                HStack(spacing: 12) {
                    Text(confirmation.text)
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let eventId = confirmation.undoes {
                        Button(.commonUndo) { changes.undo(eventId) }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.tint)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(.rect)
                            .buttonStyle(.plain)
                            .disabled(changes.isSending)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 4)
                .frame(minHeight: 52)
                .glassEffect(.regular, in: .rect(cornerRadius: 26))
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
                .transition(reducesMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                .task(id: confirmation.id) {
                    AccessibilityNotification.Announcement(confirmation.text).post()
                    try? await Task.sleep(for: .seconds(isVoiceOverOn ? 20 : 6))
                    guard !Task.isCancelled, changes.confirmation?.id == confirmation.id else { return }
                    changes.confirmation = nil
                }
            }
        }
        .animation(reducesMotion ? .easeInOut(duration: 0.2) : .snappy, value: changes.confirmation)
        .animation(reducesMotion ? .easeInOut(duration: 0.2) : .snappy, value: changes.isDeleting)
        .sensoryFeedback(trigger: changes.confirmation) { _, new in new == nil ? nil : .success }
    }
}

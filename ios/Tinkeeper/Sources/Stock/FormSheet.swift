import SwiftUI

enum FormOutcome {
    case saved, ignored
    case failed(String)
}

/// A form in a sheet of its own.
struct FormSheet<Fields: View>: View {
    let title: LocalizedStringResource
    let saveTitle: LocalizedStringResource
    let canSave: Bool
    let save: () async -> FormOutcome
    @ViewBuilder let fields: Fields

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            FormPage(title: title, saveTitle: saveTitle, canSave: canSave, close: { dismiss() }, save: save) { fields }
        }
    }
}

/// A form that is sent to the server and stays open if that fails.
struct FormPage<Fields: View>: View {
    let title: LocalizedStringResource
    let saveTitle: LocalizedStringResource
    let canSave: Bool
    /// While it is unknown whether the first attempt arrived, only the same content may be sent.
    var isLocked = false
    /// Not the first page of its sheet, so there is a way back.
    var isPushed = false
    var onCancel: () -> Void = {}
    /// Closes the whole sheet.
    let close: () -> Void
    let save: () async -> FormOutcome
    @ViewBuilder let fields: Fields

    @State private var isSaving = false
    @State private var problem: String?

    /// Going back would lose what may have been sent.
    private var isStuck: Bool { isSaving || isLocked }

    var body: some View {
        Form {
            if let problem {
                Section {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.attention)
                } footer: {
                    if isLocked { Text(.changeMaybeSaved) }
                }
            }
            fields.disabled(isStuck)
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isStuck)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            if !isPushed || isStuck {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel, systemImage: "xmark") {
                        onCancel()
                        close()
                    }
                    .disabled(isSaving)
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                let isEnabled = canSave && !isSaving
                Button(action: submit) {
                    Text(isLocked ? .commonTryAgain : saveTitle)
                        .foregroundStyle(isEnabled ? Theme.onTint : Theme.secondary)
                }
                .buttonStyle(.glassProminent)
                .disabled(!isEnabled)
            }
        }
        .interactiveDismissDisabled(isStuck)
    }

    private func submit() {
        isSaving = true
        Task {
            switch await save() {
            case .saved: close()
            case .ignored: isSaving = false
            case let .failed(message):
                isSaving = false
                problem = message
                AccessibilityNotification.Announcement(message).post()
            }
        }
    }
}

/// A form for one stock change, in a sheet of its own.
struct ChangeSheet<Fields: View>: View {
    let title: LocalizedStringResource
    let saveTitle: LocalizedStringResource
    /// Nil while the form is incomplete.
    let request: EventRequest?
    @ViewBuilder let fields: Fields

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ChangePage(title: title, saveTitle: saveTitle, request: request, close: { dismiss() }) { fields }
        }
    }
}

/// A form for one stock change. It keeps the change, with its id, until it is known what became of it.
struct ChangePage<Fields: View>: View {
    let title: LocalizedStringResource
    let saveTitle: LocalizedStringResource
    /// Nil while the form is incomplete.
    let request: EventRequest?
    var isPushed = false
    /// Before it closes, with what the server has stored.
    var onSaved: (EventRequest) -> Void = { _ in }
    let close: () -> Void
    @ViewBuilder let fields: Fields

    @Environment(AppModel.self) private var model
    @Environment(StockChanges.self) private var changes
    @State private var unsure: EventRequest?

    var body: some View {
        FormPage(
            title: title, saveTitle: saveTitle, canSave: (unsure ?? request) != nil && !changes.isSending,
            isLocked: unsure != nil, isPushed: isPushed, onCancel: { if unsure != nil { model.stockChanged() } },
            close: close, save: send
        ) { fields }
    }

    private func send() async -> FormOutcome {
        guard let request = unsure ?? request else { return .ignored }
        switch await changes.send(request) {
        case .done:
            onSaved(request)
            return .saved
        case .ignored: return .ignored
        case let .refused(message):
            unsure = nil
            return .failed(message)
        case let .unsure(message):
            unsure = request
            return .failed(message)
        }
    }
}

/// A number to type or to step.
struct CountField: View {
    let title: LocalizedStringResource
    @Binding var count: Int
    let range: ClosedRange<Int>
    var showsTitle = true

    /// Follows every key, because the number pad has no return key to finish with.
    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 12) {
            if showsTitle { Text(title).accessibilityHidden(true) }
            TextField(title, text: $text)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.trailing)
                .font(.wide(.title3))
                .foregroundStyle(Theme.ink)
                .focused($isFocused)
            Stepper(title, value: $count, in: range).labelsHidden()
        }
        .onChange(of: count, initial: true) { if Int(text) != count { text = "\(count)" } }
        .onChange(of: text) {
            if let typed = Int(text) { count = min(max(typed, range.lowerBound), range.upperBound) }
        }
        .onChange(of: isFocused) { if !isFocused { text = "\(count)" } }
    }
}

/// A weight or volume to type, with a comma or a point.
struct AmountField: View {
    let title: LocalizedStringResource
    @Binding var amount: Double?
    var prompt: LocalizedStringResource?

    /// Kept as text, because a number format reads "2.5" as 2 where a comma is usual.
    @State private var text = ""

    var body: some View {
        TextField(title, text: $text, prompt: prompt.map { Text($0) })
            .keyboardType(.decimalPad)
            .onChange(of: amount, initial: true) {
                if Self.parse(text) != amount { text = amount.map { Self.format($0) } ?? "" }
            }
            .onChange(of: text) { amount = Self.parse(text) }
    }

    nonisolated static func parse(_ text: String) -> Double? {
        guard let value = Double(text.trimmed.replacing(",", with: ".")), value.isFinite else { return nil }
        return value
    }

    nonisolated static func format(_ amount: Double, locale: Locale = .current) -> String {
        amount.formatted(.number.precision(.fractionLength(0...3)).grouping(.never).locale(locale))
    }
}

struct LocationPicker: View {
    let title: LocalizedStringResource
    let locations: [Location]
    @Binding var selection: UUID

    var body: some View {
        Picker(title, selection: $selection) {
            ForEach(locations) { Text($0.name).tag($0.id) }
        }
    }
}

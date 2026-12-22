import SwiftUI

/// Minus, count and plus in a capsule.
struct CountStepper: View {
    let count: Int
    var label = "Count"
    var minimum = 0
    var canAdd = true
    var canTakeAway = true
    var fill = Theme.fill
    let change: (Int) -> Void

    var body: some View {
        HStack(spacing: 0) {
            button("minus", difference: -1).disabled(!canTakeAway || count <= minimum)
            Text(count, format: .number)
                .font(.callout.weight(.semibold).monospacedDigit())
                .contentTransition(.numericText(value: Double(count)))
                .frame(minWidth: 20)
                .fixedSize()
            button("plus", difference: 1).disabled(!canAdd)
        }
        .background(fill, in: .capsule)
        .animation(.snappy(duration: 0.2), value: count)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue(Text(count, format: .number))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment where canAdd: change(1)
            case .decrement where canTakeAway && count > minimum: change(-1)
            default: break
            }
        }
    }

    private func button(_ icon: String, difference: Int) -> some View {
        Button { change(difference) } label: {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 38, height: 38)
                .padding(.vertical, 3)
                .padding(.horizontal, 3)
                .contentShape(.rect)
        }
        .buttonStyle(StepButtonStyle())
        .padding(.vertical, -3)
    }

    private struct StepButtonStyle: ButtonStyle {
        @Environment(\.isEnabled) private var isEnabled

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .foregroundStyle(Theme.ink.opacity(isEnabled ? (configuration.isPressed ? 0.5 : 1) : 0.3))
        }
    }
}

/// A filled or quiet capsule. Text buttons of the scan list and of sorting.
struct PillStyle: ButtonStyle {
    /// `raised` is for tinted backgrounds, where `quiet` would not stand out.
    enum Kind { case quiet, raised, tint, attention }
    var kind = Kind.quiet
    var height: CGFloat = 38
    var isWide = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, 15)
            .frame(maxWidth: isWide ? .infinity : nil, minHeight: height)
            .background(background, in: .capsule)
            .padding(.vertical, max(0, (44 - height) / 2))
            .contentShape(.rect)
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.45)
    }

    private var foreground: Color {
        switch kind {
        case .quiet, .raised: Theme.ink
        case .tint: Theme.onTint
        case .attention: Theme.onTag
        }
    }

    private var background: Color {
        switch kind {
        case .quiet: Theme.fill
        case .raised: Theme.background
        case .tint: Theme.tint
        case .attention: Theme.tag
        }
    }
}

/// Asks for an expiry date, or for none.
struct ExpirySheet: View {
    let title: String
    let choose: (LocalDate?) -> Void
    private let hadDate: Bool
    @State private var date: Date
    @State private var text = ""
    @FocusState private var isTyping: Bool
    @Environment(\.dismiss) private var dismiss

    init(title: String, date: LocalDate?, choose: @escaping (LocalDate?) -> Void) {
        self.title = title
        self.choose = choose
        hadDate = date != nil
        _date = State(initialValue: date?.date ?? .now)
    }

    private var typed: LocalDate? { PrintedDate.typed(text, today: LocalDate(.now)) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    Text(title).font(.headline).multilineTextAlignment(.center)
                    TextField("Type it, such as 120327 or 0327", text: $text)
                        .keyboardType(.numberPad)
                        .font(.title3.weight(.semibold).monospacedDigit())
                        .multilineTextAlignment(.center)
                        .focused($isTyping)
                        .frame(minHeight: 48)
                        .background(Theme.fill, in: .capsule)
                        .accessibilityLabel("Expiry date as digits")
                    if !text.isEmpty {
                        Text(typed.map(ScanText.date) ?? "Day, month and year, or month and year")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(typed == nil ? Theme.secondary : Theme.ink)
                    }
                    DatePicker("Expiry date", selection: $date, displayedComponents: .date)
                        .datePickerStyle(.graphical)
                    Button(hadDate ? "Remove date" : "No date") {
                        choose(nil)
                        dismiss()
                    }
                    .buttonStyle(PillStyle(height: 44))
                }
                .padding(.horizontal, 20)
            }
            .navigationTitle("Expiry date")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Set date", systemImage: "checkmark") {
                        choose(LocalDate(date))
                        dismiss()
                    }
                    .disabled(!text.isEmpty && typed == nil)
                }
            }
            .onChange(of: text) { if let typed { date = typed.date } }
            // Another choice in the calendar replaces what was typed.
            .onChange(of: date) { if typed != LocalDate(date) { text = "" } }
            .onAppear { isTyping = true }
        }
        .presentationDetents([.fraction(0.75), .large])
        .presentationBackground(Theme.background)
    }
}

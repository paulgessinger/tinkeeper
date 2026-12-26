import SwiftUI

/// Minus, count and plus in a capsule.
struct CountStepper: View {
    let count: Int
    var label = LocalizedStringResource.fieldCount
    var minimum = 0
    var canAdd = true
    var canTakeAway = true
    var fill = Theme.fill
    /// Instead of the minus for the last one, if taking that away does more.
    var lastIcon: String?
    let change: (Int) -> Void
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        HStack(spacing: 0) {
            button(count == 1 ? lastIcon ?? "minus" : "minus", difference: -1).disabled(!canTakeAway || count <= minimum)
            Text(count, format: .number)
                .font(.callout.weight(.semibold).monospacedDigit())
                .contentTransition(reducesMotion ? .identity : .numericText(value: Double(count)))
                .frame(minWidth: 20)
                .fixedSize()
            button("plus", difference: 1).disabled(!canAdd)
        }
        .background(fill, in: .capsule)
        .animation(reducesMotion ? nil : .snappy(duration: 0.2), value: count)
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
                .contentTransition(reducesMotion ? .identity : .symbolEffect(.replace))
                .frame(width: 44, height: PillStyle.usualHeight)
                .contentShape(.rect)
        }
        .buttonStyle(StepButtonStyle())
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
    /// Of everything that can be tapped in the scanner, so that what is next to each other fits together.
    static let usualHeight: CGFloat = 44
    var kind = Kind.quiet
    var height = Self.usualHeight
    var isWide = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, 15)
            .frame(maxWidth: isWide ? .infinity : nil, minHeight: height)
            .background(background, in: .capsule)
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

/// Asks what one item weighs, or for no weight.
struct WeightSheet: View {
    let title: String
    /// How many get it.
    let count: Int
    let choose: (Int?) -> Void
    private let hadWeight: Bool
    @State private var weight: WeightDraft
    @Environment(\.dismiss) private var dismiss

    init(title: String, count: Int, weight: Int?, choose: @escaping (Int?) -> Void) {
        self.title = title
        self.count = count
        self.choose = choose
        hadWeight = weight != nil
        _weight = State(initialValue: WeightDraft(weight))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    WeightRow(weight: $weight, prompt: .fieldWeightAdd, startsTyping: true)
                } header: {
                    Text(title)
                } footer: {
                    WeightNote(weight: weight, count: count)
                }
                Button(hadWeight ? .weightRemove : .scanNoWeight) {
                    choose(nil)
                    dismiss()
                }
            }
            .navigationTitle(.fieldWeight)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel, systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(.weightSet, systemImage: "checkmark") {
                        choose(weight.grams)
                        dismiss()
                    }
                    .disabled(weight.grams == nil)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Asks for an expiry date, or for none.
struct ExpirySheet: View {
    let title: String
    let choose: (LocalDate?) -> Void
    private let hadDate: Bool
    @State private var date: LocalDate?
    @Environment(\.dismiss) private var dismiss

    init(title: String, date: LocalDate?, choose: @escaping (LocalDate?) -> Void) {
        self.title = title
        self.choose = choose
        hadDate = date != nil
        _date = State(initialValue: date ?? LocalDate(.now))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    Text(title).font(.headline).multilineTextAlignment(.center)
                    ExpiryEntry(date: $date, startsTyping: true)
                    Button(hadDate ? .expiryRemove : .lotNoDate) {
                        choose(nil)
                        dismiss()
                    }
                    .buttonStyle(PillStyle())
                }
                .padding(.horizontal, 20)
            }
            .navigationTitle(.fieldExpiryDate)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel, systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(.expirySet, systemImage: "checkmark") {
                        choose(date)
                        dismiss()
                    }
                    .disabled(date == nil)
                }
            }
        }
        .presentationDetents([.fraction(0.75), .large])
        .presentationBackground(Theme.background)
    }
}

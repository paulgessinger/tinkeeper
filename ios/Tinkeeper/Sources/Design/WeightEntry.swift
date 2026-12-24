import SwiftUI

/// The weight of one item as typed, in grams or kilograms.
nonisolated struct WeightDraft: Equatable {
    var text = ""
    var unit = SizeUnit.gram

    static let units = [SizeUnit.gram, .kilogram]
    /// Less than the server takes, because "800 kg" was meant to be grams.
    private static let range = 1.0...100_000

    /// Always in grams. With kilograms chosen beforehand, typing 800 over "1.5" would be 800 kg.
    init(_ grams: Int? = nil) {
        if let grams { text = String(grams) }
    }

    /// Nil without a weight, and for what is not one. Grams have no separator: "1.000 g" was meant to be a thousand,
    /// and reads as one.
    var grams: Int? {
        if unit == .gram, text.contains(where: { ",.".contains($0) }) { return nil }
        guard let amount = AmountField.parse(text) else { return nil }
        let value = amount * unit.factor, whole = value.rounded()
        guard abs(value - whole) < 0.001, Self.range.contains(whole) else { return nil }
        return Int(whole)
    }

    var isInvalid: Bool { !text.trimmed.isEmpty && grams == nil }

    /// What is wrong with it, or what several items weigh together, as only one of them is entered.
    func note(count: Int) -> LocalizedStringResource? {
        if isInvalid { return .weightInvalid }
        guard let grams, count > 1 else { return nil }
        return .weightTogether(
            count: count, weight: StockText.weight(grams), total: StockText.size(Size(value: Double(grams) * Double(count), unit: .gram)))
    }
}

/// The number and its unit, for the end of a line that says what it is.
struct WeightField: View {
    @Binding var weight: WeightDraft
    var prompt = LocalizedStringResource.weightOptional
    var startsTyping = false
    @FocusState private var isTyping: Bool

    var body: some View {
        HStack(spacing: 8) {
            TextField(.weightOfOne, text: $weight.text, prompt: Text(prompt).font(.body))
                .keyboardType(.decimalPad)
                .foregroundStyle(weight.isInvalid ? Theme.attention : Theme.ink)
                .focused($isTyping)
            Picker(.fieldUnit, selection: $weight.unit) {
                ForEach(WeightDraft.units, id: \.self) { Text($0.title) }
            }
            .labelsHidden()
            .tint(Theme.ink)
            .fixedSize()
        }
        .onAppear { if startsTyping { isTyping = true } }
    }
}

/// A line of a `Form`, next to a ``CountField``.
struct WeightRow: View {
    @Binding var weight: WeightDraft
    var prompt = LocalizedStringResource.weightOptional
    var startsTyping = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Text(.weightOfOne).accessibilityHidden(true)
            WeightField(weight: $weight, prompt: prompt, startsTyping: startsTyping)
                .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
                .font(.wide(.title3))
        }
    }
}

/// Below the field.
struct WeightNote: View {
    let weight: WeightDraft
    let count: Int
    /// What a shop's label says.
    var read: Int?

    var body: some View {
        if let read, weight.grams == read { Text(.weightRead).foregroundStyle(Theme.secondary) }
        if let note = weight.note(count: count) {
            Text(note).foregroundStyle(weight.isInvalid ? Theme.attention : Theme.secondary)
        }
    }
}

#if DEBUG
#Preview {
    @Previewable @State var weight = WeightDraft(500)
    Form {
        Section { WeightRow(weight: $weight) } footer: { WeightNote(weight: weight, count: 2) }
    }
}
#endif

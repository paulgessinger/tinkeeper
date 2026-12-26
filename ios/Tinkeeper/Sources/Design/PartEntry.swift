import SwiftUI

/// A part of one item as typed, at most what is in it.
nonisolated struct PartDraft: Equatable {
    /// What is in it, at most.
    var most: Part
    var text: String
    var unit: SizeUnit

    /// Always in the smaller unit, for the same reason as a ``WeightDraft``.
    init(of most: Part, value: Int? = nil) {
        self.most = most
        text = value.map(String.init) ?? ""
        unit = SizeUnit(for: 1, in: most.unit)
    }

    var units: [SizeUnit] { SizeUnit.allCases.filter { $0.base == most.unit } }

    /// Also more than there is.
    private var typed: Int? {
        if unit.factor == 1, text.contains(where: { ",.".contains($0) }) { return nil }
        guard let amount = AmountField.parse(text) else { return nil }
        let value = amount * unit.factor, whole = value.rounded()
        guard abs(value - whole) < 0.001, (1...1_000_000_000_000).contains(whole) else { return nil }
        return Int(whole)
    }

    /// Nil while there is none, for what is not one, and for more than there is.
    var part: Part? {
        guard let typed, typed <= most.value else { return nil }
        return Part(value: typed, unit: most.unit)
    }

    var isAll: Bool { part == most }
    var isInvalid: Bool { !text.trimmed.isEmpty && part == nil }

    var problem: LocalizedStringResource? {
        guard isInvalid else { return nil }
        if typed != nil { return .partTooMuch(most: StockText.part(most)) }
        // "0.25 kg" is not a whole number, but right.
        return unit.factor == 1 ? .partInvalid : .partTooLittle(least: StockText.part(Part(value: 1, unit: most.unit)))
    }

    /// For pieces, which are counted and not typed.
    var count: Int {
        get { typed ?? 0 }
        set { text = String(min(max(1, newValue), most.value)) }
    }
}

/// The number and its unit. Pieces also have buttons for one more or less.
struct PartField: View {
    let title: LocalizedStringResource
    @Binding var draft: PartDraft
    var startsTyping = false
    @FocusState private var isTyping: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        layout {
            TextField(title, text: $draft.text, prompt: Text(verbatim: "0"))
                .keyboardType(draft.most.unit == .pieces ? .numberPad : .decimalPad)
                .foregroundStyle(draft.isInvalid ? Theme.attention : Theme.ink)
                .focused($isTyping)
            if draft.most.unit == .pieces {
                Stepper(title, value: $draft.count, in: 1...draft.most.value).labelsHidden()
            } else {
                Picker(.fieldUnit, selection: $draft.unit) {
                    ForEach(draft.units, id: \.self) { Text($0.title) }
                }
                .labelsHidden()
                .tint(Theme.ink)
                .fixedSize()
            }
        }
        // Pieces have the buttons, and the keyboard would cover what is below.
        .onAppear { if startsTyping, draft.most.unit != .pieces { isTyping = true } }
    }
}

/// A line of a `Form`.
struct PartRow: View {
    let title: LocalizedStringResource
    @Binding var draft: PartDraft
    var startsTyping = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Text(title).accessibilityHidden(true)
            PartField(title: title, draft: $draft, startsTyping: startsTyping)
                .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
                .font(.wide(.title3))
        }
    }
}

/// Below the field.
struct PartProblem: View {
    let draft: PartDraft

    var body: some View {
        if let problem = draft.problem { Text(problem).foregroundStyle(Theme.attention) }
    }
}

#if DEBUG
#Preview {
    @Previewable @State var eggs = PartDraft(of: Part(value: 6, unit: .pieces), value: 1)
    @Previewable @State var flour = PartDraft(of: Part(value: 1000, unit: .gram))
    Form {
        PartRow(title: .leftStillInIt, draft: $eggs)
        PartRow(title: .leftStillInIt, draft: $flour)
    }
}
#endif

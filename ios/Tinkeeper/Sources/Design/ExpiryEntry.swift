import SwiftUI

/// An expiry date to type as printed on the package, or to choose in a calendar.
struct ExpiryEntry: View {
    /// Nil while what is typed is not a date yet.
    @Binding var date: LocalDate?
    var startsTyping = false

    private let start: LocalDate?
    /// The calendar always has a day selected.
    @State private var shown: Date
    @State private var text = ""
    @FocusState private var isTyping: Bool

    init(date: Binding<LocalDate?>, startsTyping: Bool = false) {
        _date = date
        self.startsTyping = startsTyping
        start = date.wrappedValue
        _shown = State(initialValue: date.wrappedValue?.date ?? .now)
    }

    private var typed: LocalDate? { PrintedDate.typed(text, today: LocalDate(.now)) }

    var body: some View {
        VStack(spacing: 12) {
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
            DatePicker("Expiry date", selection: day, displayedComponents: .date)
                .datePickerStyle(.graphical)
        }
        .onChange(of: text) {
            if !text.isEmpty {
                date = typed
                if let typed { shown = typed.date }
            } else if date == nil {
                date = start
                if let start { shown = start.date }
            }
        }
        .onAppear { if startsTyping { isTyping = true } }
    }

    /// A choice in the calendar replaces what was typed.
    private var day: Binding<Date> {
        Binding { shown } set: { new in
            shown = new
            date = LocalDate(new)
            if typed != date { text = "" }
        }
    }
}

import SwiftUI

/// Screen 7: what was bought, in what to look at and what is ready to put in.
struct ReceiptView: View {
    let model: ReceiptModel
    let close: () -> Void

    /// The lines to go through one at a time, fixed when that starts.
    struct Looking: Identifiable {
        let id = UUID()
        let lines: [UUID]
    }

    @State private var looking: Looking?
    @Environment(AppModel.self) private var app

    var body: some View {
        if let detail = model.detail {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header(detail)
                    if let problem = model.problem {
                        Text(problem).font(.subheadline).foregroundStyle(Theme.attention).padding(.top, 12)
                    }
                    section(.receiptToLookAt, model.toLookAt, detail)
                    section(.receiptReady, model.ready, detail)
                    section(.receiptDone, model.done, detail)
                    section(.receiptNotFoodSection, model.notFood, detail)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
            .animation(.snappy, value: model.ready.map(\.id))
            .animation(.snappy, value: model.toLookAt.map(\.id))
            .safeAreaInset(edge: .bottom, spacing: 0) { bottomButton }
            .sheet(item: $looking) { looking in
                ReceiptLines(model: model, lines: looking.lines) { self.looking = nil }
            }
        }
    }

    private func header(_ detail: ReceiptDetail) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(detail.chain?.rawValue ?? String(localized: .receiptUnknownShop))
                .font(.wide(.largeTitle))
                .foregroundStyle(Theme.ink)
            if let when = when(detail) {
                Text(when).font(.subheadline).foregroundStyle(Theme.secondary)
            }
            if let total = detail.total, let addsUp = detail.addsUp {
                let amount = ReceiptText.money(total, detail.currency)
                Label(
                    addsUp ? String(localized: .receiptAddsUp(total: amount)) : String(localized: .receiptDoesNotAddUp(total: amount)),
                    systemImage: addsUp ? "checkmark" : "exclamationmark.triangle")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(addsUp ? Theme.tint : Theme.attention)
                    .padding(.top, 4)
            }
        }
        .padding(.top, 4)
    }

    /// "Mon 21 Dec, 09:15"
    private func when(_ detail: ReceiptDetail) -> String? {
        guard let date = detail.date else { return detail.time }
        let day = date.date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
        return [day, detail.time].compactMap(\.self).joined(separator: ", ")
    }

    @ViewBuilder private func section(
        _ title: LocalizedStringResource, _ lines: [ReceiptLineDetail], _ detail: ReceiptDetail
    ) -> some View {
        if !lines.isEmpty {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.secondary)
                .padding(.top, 28)
                .padding(.bottom, 4)
            ForEach(lines) { line in
                ReceiptRow(model: model, line: line, currency: detail.currency) {
                    looking = Looking(lines: [line.id])
                }
                Divider().overlay(Theme.hairline)
            }
        }
    }

    @ViewBuilder private var bottomButton: some View {
        let ready = model.ready.count
        let others = model.toLookAt.count
        if ready > 0 || others > 0 {
            Button {
                Task {
                    if ready > 0 {
                        guard await model.putInReady() else { return }
                        app.stockChanged()
                    }
                    let rest = model.toLookAt.map(\.id)
                    if !rest.isEmpty { looking = Looking(lines: rest) }
                }
            } label: {
                VStack(spacing: 2) {
                    Text(ready > 0 ? .receiptPutInLines(count: ready) : .receiptLookAtLines(count: others))
                        .font(.title3.weight(.semibold))
                    if ready > 0, others > 0 {
                        Text(.receiptThenLookAt(count: others)).font(.subheadline)
                    }
                }
                .padding(.vertical, 8)
            }
            .buttonStyle(PillStyle(kind: .tint, height: 64, isWide: true))
            .disabled(model.isSending)
            .padding(.horizontal, 20)
            .padding(.bottom, 4)
            .background(Theme.background.opacity(0.9))
        } else if !model.items.isEmpty {
            Button(.commonDone, action: close)
                .buttonStyle(PillStyle(kind: .tint, height: 56, isWide: true))
                .padding(.horizontal, 20)
                .padding(.bottom, 4)
        }
    }
}

/// One line of the receipt, above the product it is thought to be.
private struct ReceiptRow: View {
    let model: ReceiptModel
    let line: ReceiptLineDetail
    let currency: Currency
    let look: () -> Void

    private var isReady: Bool { model.ready.contains { $0.id == line.id } }
    private var isDone: Bool { !model.isOpen(line) }

    var body: some View {
        HStack(spacing: 12) {
            tick
            picture.frame(width: 34, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(line.text)
                        .font(.caption.monospaced())
                        .foregroundStyle(Theme.secondary)
                        .lineLimit(1)
                    if model.isOpen(line), let level = line.level { LevelBadge(level: level) }
                }
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(line.level == .unknown && !isDone ? Theme.secondary : Theme.ink)
                    .lineLimit(2)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            action
        }
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var tick: some View {
        let isOn = isReady || line.state == .putIn || model.settledHere[line.id] != nil
        Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 26))
            .foregroundStyle(isOn ? Theme.tint : Theme.shelf)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var picture: some View {
        if let product = shownProduct {
            PackageView(shape: product.info.shape ?? .other, look: product.info.look, productId: product.id)
        } else {
            PackageView(shape: .other, look: nil, productId: line.id, isMissing: true)
        }
    }

    private var shownProduct: Product? {
        if let id = line.productId { return line.candidates.compactMap(\.product).first { $0.id == id } ?? model.product(of: line) }
        return line.level == .unknown ? nil : model.product(of: line)
    }

    private var title: String {
        if let name = model.settledHere[line.id] { return name }
        if let product = shownProduct { return StockText.title(of: product) }
        if let first = line.candidates.first, let title = ReceiptText.title(of: first) { return title }
        return String(localized: .receiptNotFound)
    }

    private var subtitle: String {
        let price = ReceiptText.price(of: line, currency)
        if line.state == .notFood { return price }
        if isReady, let product = shownProduct {
            let location = model.location(for: product).flatMap { id in model.locations.first { $0.id == id }?.name }
            return [product.parent.name, location, price].compactMap(\.self).joined(separator: ", ")
        }
        if !isDone, line.level == .guess, line.candidates.count > 1 {
            return String(localized: .receiptMatches(count: line.candidates.count, price: price))
        }
        return price
    }

    @ViewBuilder private var action: some View {
        if isReady {
            CountStepper(count: model.count(of: line), lastIcon: "xmark") { model.change(line, by: $0) }
        } else if model.isOpen(line) {
            Button(.receiptLook, action: look).buttonStyle(PillStyle(kind: .attention, height: 44))
        } else if line.state == .notFood {
            Button(.receiptFoodAfterAll) { Task { await model.setNotFood(false, line) } }
                .buttonStyle(PillStyle())
                .disabled(model.isSending)
        }
    }
}

/// Sure, Likely, Guess or Unknown.
struct LevelBadge: View {
    let level: MatchLevel

    var body: some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, 7)
            .padding(.vertical, 1)
            .background(background, in: .capsule)
            .overlay {
                switch level {
                case .likely: Capsule().strokeBorder(Theme.tint, lineWidth: 1.5)
                case .unknown: Capsule().strokeBorder(Theme.ghost, style: StrokeStyle(lineWidth: 1.2, dash: [3, 2]))
                case .sure, .guess: EmptyView()
                }
            }
            .fixedSize()
    }

    private var title: LocalizedStringResource {
        switch level {
        case .sure: .receiptLevelSure
        case .likely: .receiptLevelLikely
        case .guess: .receiptLevelGuess
        case .unknown: .receiptLevelUnknown
        }
    }

    private var foreground: Color {
        switch level {
        case .sure: Theme.onTint
        case .likely: Theme.tint
        case .guess: Theme.onTag
        case .unknown: Theme.secondary
        }
    }

    private var background: Color {
        switch level {
        case .sure: Theme.tint
        case .guess: Theme.tag
        case .likely, .unknown: .clear
        }
    }
}

nonisolated extension ReceiptText {
    /// "Gösser Natur Radler, 0,5 l"
    static func title(of candidate: ReceiptCandidate) -> String? {
        if let product = candidate.product { return StockText.title(of: product) }
        guard let found = candidate.found else { return nil }
        let name = [found.brand, found.name].compactMap(\.self).joined(separator: " ")
        let title = [name, found.quantity].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: ", ")
        return title.isEmpty ? found.code : title
    }
}

#if DEBUG
#Preview {
    @Previewable @State var model = ReceiptModel(api: ExampleAPI())
    let app = AppModel(api: ExampleAPI())
    NavigationStack {
        ReceiptView(model: model) {}
            .task { await model.read(rows: ExampleReceipt.lines) }
    }
    .environment(app)
    .environment(StockChanges(api: ExampleAPI(), model: app))
}
#endif

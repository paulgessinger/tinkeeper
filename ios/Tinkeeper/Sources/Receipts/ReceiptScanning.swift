import Foundation
import Observation

/// The lines of a receipt while its packages are scanned, see "Receipts" in `docs/design.md`.
///
/// A scanned product ticks off the open line it matches best: the one whose candidates contain it, Sure before
/// Likely before Guess, and the receipt's order between equal ones. The line's count is put in at once, and its
/// first "add" carries the line, so that the server marks it and remembers the link in the same transaction.
@Observable
final class ReceiptScanning: Identifiable {
    let receiptId: UUID
    let currency: Currency
    /// The item lines that were open or put in when the scanner opened, in the receipt's order.
    let lines: [ReceiptLineDetail]
    /// What to put in for each line, which may have been changed in the list.
    private let counts: [UUID: Int]
    /// The product of each line that is done: put in before, or ticked off in this scanner.
    private(set) var ticked: [UUID: UUID] = [:]
    /// The row of the scanner that ticked each line off, which alone may open it again.
    private var tickedBy: [UUID: UUID] = [:]
    /// Products the user said are not on the receipt. They are counted as usual until the scanner closes.
    private(set) var besides: Set<UUID> = []

    init(_ detail: ReceiptDetail, count: (ReceiptLineDetail) -> Int = \.count) {
        receiptId = detail.id
        currency = detail.currency
        lines = detail.items.filter { $0.state == nil || $0.state == .putIn }
        counts = Dictionary(uniqueKeysWithValues: lines.map { ($0.id, count($0)) })
        for line in lines where line.state == .putIn {
            if let product = line.productId { ticked[line.id] = product }
        }
    }

    var openLines: [ReceiptLineDetail] { lines.filter { $0.state == nil && ticked[$0.id] == nil } }

    func count(of line: ReceiptLineDetail) -> Int { counts[line.id] ?? line.count }

    func isOpen(_ lineId: UUID) -> Bool { openLines.contains { $0.id == lineId } }

    /// The lines that are done for this product.
    func tickedLines(of product: Product) -> [ReceiptLineDetail] {
        lines.filter { ticked[$0.id] == product.id }
    }

    /// What was put in from the receipt for this product.
    func countPutIn(of product: Product) -> Int { tickedLines(of: product).reduce(0) { $0 + count(of: $1) } }

    /// The line a scan of this product ticks off, if any. Once one of its lines is done, only another line with the
    /// same text is, as shops print a product twice that was bought twice. A different line that is weaker is not.
    func line(for product: Product) -> ReceiptLineDetail? {
        let done = Set(tickedLines(of: product).map(\.text))
        guard done.isEmpty else { return openLines.first { done.contains($0.text) } }
        let matching = openLines.enumerated().filter { _, line in
            line.candidates.contains { $0.product?.id == product.id }
        }
        return matching.min { Self.rank($0) < Self.rank($1) }?.element
    }

    private static func rank(_ entry: (offset: Int, element: ReceiptLineDetail)) -> (Int, Int) {
        let level = switch entry.element.level {
        case .sure: 0
        case .likely: 1
        case .guess: 2
        case .unknown, nil: 3
        }
        return (level, entry.offset)
    }

    func mark(of line: ReceiptLineDetail) -> ReceiptMark {
        ReceiptMark(lineId: line.id, amount: line.amount, currency: currency.rawValue)
    }

    func line(_ id: UUID) -> ReceiptLineDetail? { lines.first { $0.id == id } }

    func tick(_ line: ReceiptLineDetail, with product: Product, by rowId: UUID) {
        ticked[line.id] = product.id
        tickedBy[line.id] = rowId
    }

    func isTicked(_ lineId: UUID, by rowId: UUID) -> Bool { tickedBy[lineId] == rowId }

    /// Nothing of the row is in the stock: its "add" was undone, which opens the line again on the server, or never
    /// made.
    func untick(_ lineId: UUID, by rowId: UUID) {
        guard tickedBy[lineId] == rowId else { return }
        ticked[lineId] = nil
        tickedBy[lineId] = nil
    }

    func countBesides(_ product: Product) { besides.insert(product.id) }
}

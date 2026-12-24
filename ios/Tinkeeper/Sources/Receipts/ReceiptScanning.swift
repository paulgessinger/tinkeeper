import Foundation
import Observation

/// The open lines of a receipt while its packages are scanned, see "Receipts" in `docs/design.md`.
///
/// A scanned product ticks off the open line it matches best: the one whose candidates contain it, Sure before
/// Likely before Guess, and the receipt's order between equal ones. The line's count is put in at once, and its
/// first "add" carries the line, so that the server marks it and remembers the link in the same transaction.
@Observable
final class ReceiptScanning: Identifiable {
    let receiptId: UUID
    let currency: Currency
    /// The item lines that were open when the scanner opened, in the receipt's order.
    let lines: [ReceiptLineDetail]
    /// Ticked off in this scanner: the product of each line.
    private(set) var ticked: [UUID: UUID] = [:]

    init(_ detail: ReceiptDetail) {
        receiptId = detail.id
        currency = detail.currency
        lines = detail.items.filter { $0.state == nil }
    }

    var openLines: [ReceiptLineDetail] { lines.filter { ticked[$0.id] == nil } }

    /// The line this product was ticked off on here, if any.
    func tickedLine(of product: Product) -> ReceiptLineDetail? {
        lines.first { ticked[$0.id] == product.id }
    }

    /// The open line it matches best, if any.
    func line(for product: Product) -> ReceiptLineDetail? {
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

    func tick(_ line: ReceiptLineDetail, with product: Product) { ticked[line.id] = product.id }

    /// Its "add" was undone, which opens the line again on the server.
    func untick(_ lineId: UUID) { ticked[lineId] = nil }
}

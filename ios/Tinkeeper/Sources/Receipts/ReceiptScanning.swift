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
    /// Barcodes that are new for the household, with the line each was scanned for. That line waits on the receipt
    /// with it as the chosen candidate, as "Scan the package" on the line's page does, and is sorted out there.
    private(set) var found: [UUID: FoundProduct] = [:]
    private var foundBy: [UUID: UUID] = [:]
    /// New barcodes the user said are not on the receipt. They go to the inbox until the scanner closes.
    private(set) var codesBesides: Set<String> = []

    init(
        _ detail: ReceiptDetail, count: (ReceiptLineDetail) -> Int = \.count, found: [UUID: FoundProduct] = [:]
    ) {
        receiptId = detail.id
        currency = detail.currency
        lines = detail.items.filter { $0.state == nil || $0.state == .putIn }
        counts = Dictionary(uniqueKeysWithValues: lines.map { ($0.id, count($0)) })
        for line in lines where line.state == .putIn {
            if let product = line.productId { ticked[line.id] = product }
        }
        // Got a barcode the last time the scanner was open. No row of this one may take it back.
        self.found = found.filter { id, _ in lines.contains { $0.id == id && $0.state == nil } }
    }

    var openLines: [ReceiptLineDetail] {
        lines.filter { $0.state == nil && ticked[$0.id] == nil && found[$0.id] == nil }
    }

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

    func countBesides(code: String) { codesBesides.insert(code) }

    /// The open line a new barcode goes to by itself: one of whose candidates from Open Food Facts has it. Once it has
    /// a line, only another one with the same text, as for the household's products.
    func line(forNew code: String) -> ReceiptLineDetail? {
        let taken = Set(lines.filter { found[$0.id]?.code == code }.map(\.text))
        guard taken.isEmpty else { return openLines.first { taken.contains($0.text) } }
        return openLines.first { line in line.candidates.contains { $0.found?.code == code } }
    }

    /// The line a new barcode was scanned for before.
    func line(takenBy code: String) -> ReceiptLineDetail? {
        lines.first { found[$0.id]?.code == code }
    }

    func choose(_ product: FoundProduct, for line: ReceiptLineDetail, by rowId: UUID) {
        found[line.id] = product
        foundBy[line.id] = rowId
    }

    /// Its row was removed: the line is open again.
    func release(_ lineId: UUID, by rowId: UUID) {
        guard foundBy[lineId] == rowId else { return }
        found[lineId] = nil
        foundBy[lineId] = nil
    }
}

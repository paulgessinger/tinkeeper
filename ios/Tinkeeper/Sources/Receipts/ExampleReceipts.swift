#if DEBUG
import Foundation
import Synchronization

/// A made-up receipt, in the layout of REWE, whose lines match the example products in every way the list shows.
enum ExampleReceipt {
    static let text = """
        R E W E
        Beispielweg 7
        12345 Musterstadt
        EUR
        GOESS.RADL.0,00 6,39 A
        PFAND 0,48 EUR 0,48 A *
        BANANE CHIQUITA 2,46 B
        1,236 kg x 1,99 EUR/kg
        COOP EIER 3,29 B
        MONINI CLASSICO 8,99 A
        BARILLA SPAGH.NR5 3,58 B
        2 Stk x 1,79
        RAUCH APPLE JUICE 1L 1,99 A
        AROY-D COCONUT 1,49 B
        TRAGETASCHE 0,25 A
        SUMME EUR 28,92
        Geg. EC-Cash EUR 28,92
        Datum: 21.12.2026
        Uhrzeit: 09:15:02 Uhr
        21.12.2026 09:15 Bon-Nr.:4321
        REWE Markt GmbH
        """

    static var lines: [String] { text.components(separatedBy: "\n") }
}

/// Answers like the server is meant to, from the example products, and keeps receipts while the app runs. Matching
/// follows `server/src/tinkeeper/receipts.py` in short; the server's is the one that counts.
extension ExampleAPI: ReceiptsAPI {
    private static let receipts = Mutex<[UUID: ReceiptDetail]>([:])
    /// A line the household has put in before.
    private static let links = ["monini classico": "Classico"]
    /// What the copy of Open Food Facts would find.
    private static let found = [
        FoundProduct(
            code: "9000000000001",
            info: ProductInfo(name: "Natur Radler", brand: "Gösser", size: Size(value: 500, unit: .millilitre), shape: .beer)),
        FoundProduct(
            code: "9000000000002",
            info: ProductInfo(name: "Märzen", brand: "Gösser", size: Size(value: 500, unit: .millilitre), shape: .beer)),
    ]

    func canReadReceipts() async -> Bool { true }

    func openReceipts() async throws -> [ReceiptSummary] {
        Self.receipts.withLock { $0.values }.compactMap { detail in
            let open = detail.items.filter { $0.state == nil }.count
            guard open > 0 else { return nil }
            return ReceiptSummary(
                id: detail.id, chain: detail.chain, date: detail.date, time: detail.time, openCount: open, createdAt: .now)
        }
    }

    /// What adding without a barcode sends for a line.
    static func mark(_ event: EventRequest) {
        guard case let .add(id, productId, _, _, _, _, _, receipt?) = event else { return }
        for (receiptId, detail) in receipts.withLock({ $0 }) {
            guard let index = detail.lines.firstIndex(where: { $0.id == receipt.lineId }) else { continue }
            receipts.withLock {
                $0[receiptId]?.lines[index].state = .putIn
                $0[receiptId]?.lines[index].productId = productId
                $0[receiptId]?.lines[index].eventId = id
                $0[receiptId]?.lines[index].level = nil
                $0[receiptId]?.lines[index].candidates = []
            }
        }
    }

    func readReceipt(_ request: ReceiptCreate) async throws -> ReceiptDetail {
        let products = try await self.products().parents.flatMap(\.products)
        let sum = request.lines.reduce(0) { $0 + $1.amount + $1.deposit }
        let detail = ReceiptDetail(
            id: request.id, chain: request.chain, date: request.date, time: request.time, number: request.number,
            currency: request.currency, total: request.total, alreadyRead: false, addsUp: request.total.map { $0 == sum },
            lines: request.lines.map { line in
                var detail = ReceiptLineDetail(
                    id: line.id, kind: line.kind, text: line.text, amount: line.amount, count: line.count,
                    countFromDeposit: line.countFromDeposit, unitPrice: line.unitPrice, grams: line.grams,
                    deposit: line.deposit, discount: line.discount, candidates: [])
                if line.kind == .item { (detail.level, detail.candidates) = Self.match(line.text, in: products) }
                return detail
            })
        return Self.receipts.withLock {
            if let stored = $0[request.id] { return stored }
            $0[request.id] = detail
            return detail
        }
    }

    func receipt(_ id: UUID) async throws -> ReceiptDetail {
        guard let stored = Self.receipts.withLock({ $0[id] }) else { throw APIError.rejected(code: "not_found", message: "") }
        return stored
    }

    func putIn(_ request: ReceiptPutIn, on receiptId: UUID) async throws -> ReceiptDetail {
        try change(receiptId) { detail in
            for line in request.lines {
                guard let index = detail.lines.firstIndex(where: { $0.id == line.lineId }) else { continue }
                detail.lines[index].state = .putIn
                detail.lines[index].productId = line.productId
                detail.lines[index].eventId = line.eventId
                detail.lines[index].count = line.count
                detail.lines[index].level = nil
                detail.lines[index].candidates = detail.lines[index].candidates.filter {
                    $0.product?.id == line.productId || ($0.found != nil && $0.found?.code == line.code)
                }
            }
        }
    }

    func setNotFood(_ isNotFood: Bool, line lineId: UUID, on receiptId: UUID) async throws -> ReceiptDetail {
        try change(receiptId) { detail in
            guard let index = detail.lines.firstIndex(where: { $0.id == lineId }) else { return }
            detail.lines[index].state = isNotFood ? .notFood : nil
        }
    }

    private func change(_ id: UUID, _ change: (inout ReceiptDetail) -> Void) throws -> ReceiptDetail {
        try Self.receipts.withLock {
            guard var detail = $0[id] else { throw APIError.rejected(code: "not_found", message: "") }
            change(&detail)
            $0[id] = detail
            return detail
        }
    }

    private static func match(_ text: String, in products: [Product]) -> (MatchLevel, [ReceiptCandidate]) {
        let wanted = words(text)
        if let name = links[wanted.joined(separator: " ")], let product = products.first(where: { $0.displayName == name }) {
            return (.sure, [ReceiptCandidate(product: product)])
        }
        let own = products.map { ($0, score(wanted, [$0.info.brand, $0.displayName, $0.parent.name])) }
            .filter { $0.1 >= 0.5 }.sorted { $0.1 > $1.1 }
        let strong = own.filter { $0.1 >= 0.8 }
        var candidates = own.prefix(3).map { ReceiptCandidate(product: $0.0) }
        if strong.count == 1 { return (.likely, candidates) }
        if strong.isEmpty {
            let more = found.filter { score(wanted, [$0.info.brand, $0.info.name]) >= 0.5 }
            candidates += more.prefix(3 - candidates.count).map { ReceiptCandidate(found: $0) }
        }
        return (candidates.isEmpty ? .unknown : .guess, candidates)
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().replacing("ö", with: "oe").replacing("ä", with: "ae").replacing("ü", with: "ue")
            .split { !$0.isLetter }.map(String.init)
    }

    private static func score(_ wanted: [String], _ names: [String?]) -> Double {
        let have = names.compactMap { $0 }.flatMap(words)
        let total = wanted.reduce(0) { $0 + $1.count }
        guard total > 0 else { return 0 }
        let found = wanted.filter { word in have.contains { $0.hasPrefix(word) } }.reduce(0) { $0 + $1.count }
        return Double(found) / Double(total)
    }
}
#endif

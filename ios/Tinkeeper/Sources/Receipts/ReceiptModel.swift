import CoreImage
import Foundation
import Observation

/// One receipt from the photo to the last line, see "Receipts" in `docs/design.md`: the lines that were matched well
/// are put in together, the others one at a time.
@Observable
final class ReceiptModel {
    enum Phase: Equatable {
        case choosing, reading
        /// With a ``ReceiptDetail``, or only the rows where the API cannot match them.
        case read
        case failed(String)
    }

    let api: any TinkeeperAPI
    /// Nil where the server cannot do it yet. A debug build then still shows the rows.
    let receipts: (any ReceiptsAPI)?

    private(set) var phase = Phase.choosing
    /// What ``ReceiptReader`` recognized, for collecting the layouts of other chains.
    private(set) var rows: [String] = []
    private(set) var receipt: Receipt?
    private(set) var detail: ReceiptDetail?
    private(set) var locations: [Location] = []
    /// By product, for its default location.
    private(set) var parents: [UUID: ParentSummary] = [:]
    /// Counts changed in the list.
    private(set) var counts: [UUID: Int] = [:]
    /// Counted down to 0 in the list, which moves them to the lines to look at.
    private(set) var unticked: Set<UUID> = []
    /// Barcodes new for the household, scanned for a line in the scanner. Each is the line's chosen candidate.
    private(set) var scannedNew: [UUID: FoundProduct] = [:]
    private(set) var isSending = false
    private var madeParents: Set<UUID> = []
    /// Receipts with lines still to put in, to go on with one of them.
    private(set) var openReceipts: [ReceiptSummary] = []
    /// What went wrong the last time something was sent.
    var problem: String?

    /// Where ``scannedNew`` is kept while the receipt is not finished.
    private let kept: ReceiptBarcodes
    /// Asked each time, as it can be turned on while this page is open.
    private let collection: () -> ReceiptCollection
    /// Where the photo that is being read was kept.
    private var collected: URL?

    init(
        api: any TinkeeperAPI, kept: ReceiptBarcodes = ReceiptBarcodes(),
        collection: @escaping () -> ReceiptCollection = { ReceiptCollection() }
    ) {
        self.api = api
        self.kept = kept
        self.collection = collection
        receipts = api.receipts
    }

    /// Whether the way into receipts shows: only where the server can match them, and in debug builds for the rows.
    static func isAvailable(with api: any TinkeeperAPI) async -> Bool {
        #if DEBUG
        return true
        #else
        guard let receipts = api.receipts else { return false }
        return await receipts.canReadReceipts()
        #endif
    }

    // MARK: Reading

    /// The pages of one receipt, which may be too long for one photo.
    func read(_ pages: [CIImage]) async {
        phase = .reading
        var rows: [String] = []
        for page in pages { rows += await ReceiptReader.rows(in: page) }
        do {
            collected = try await collection().save(pages, rows: rows)
        } catch {
            problem = error.localizedDescription
        }
        await read(rows: rows)
    }

    func read(rows: [String]) async {
        phase = .reading
        self.rows = rows
        let receipt = ReceiptParser.parse(rows)
        guard !receipt.lines.isEmpty else {
            return phase = .failed(String(localized: rows.isEmpty ? .receiptNoText : .receiptNoLines))
        }
        self.receipt = receipt
        guard let receipts else { return phase = .read }
        do {
            // A server older than receipts. A debug build then only shows the rows.
            guard await receipts.canReadReceipts() else { return phase = .read }
            try await load { try await receipts.readReceipt(ReceiptCreate(receipt)) }
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Goes on with one that was read before.
    func open(_ summary: ReceiptSummary) async {
        guard let receipts else { return }
        phase = .reading
        do {
            try await load { try await receipts.receipt(summary.id) }
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func load(_ receipt: () async throws -> ReceiptDetail) async throws {
        async let products = api.products()
        async let stock = api.stock()
        let detail = try await receipt()
        self.detail = detail
        if let entry = collected {
            collected = nil
            try? collection().saveMatched(detail, in: entry)
        }
        scannedNew = kept.load(detail.id)
        keepScanned()
        parents = Dictionary(
            try await products.parents.flatMap { parent in parent.products.map { ($0.id, parent.parent) } },
            uniquingKeysWith: { first, _ in first })
        locations = try await stock.locations
        phase = .read
    }

    /// For the first page. Nothing is shown where they cannot be loaded.
    func loadOpenReceipts() async {
        guard let receipts else { return }
        openReceipts = (try? await receipts.openReceipts()) ?? []
    }

    /// Back to taking the photo.
    func startOver() {
        (phase, rows, receipt, detail, counts, unticked, problem) = (.choosing, [], nil, nil, [:], [], nil)
        scannedNew = [:]
        collected = nil
    }

    // MARK: The lines

    var items: [ReceiptLineDetail] { (detail?.items ?? []).map(withScanned) }

    /// For "Scan the packages": the lines as the list shows them.
    func scanning() -> ReceiptScanning? {
        detail.map { ReceiptScanning($0, count: count(of:), found: scannedNew) }
    }

    /// What was scanned for its lines in the scanner of this receipt.
    func scanned(_ found: [UUID: FoundProduct]) {
        scannedNew.merge(found) { _, new in new }
        keepScanned()
    }

    /// Only for lines that are still open, and barcodes that are still new: once another line
    /// with the same package was put in, a product has it, and the line is matched to that.
    private func keepScanned() {
        guard let detail else { return }
        let open = Set(detail.items.filter(isOpen).map(\.id))
        let known = Set(detail.lines.flatMap { $0.candidates.compactMap(\.product).flatMap(\.barcodes).map(\.code) })
        scannedNew = scannedNew.filter { open.contains($0.key) && !known.contains($0.value.code) }
        kept.save(scannedNew, for: detail.id)
    }

    /// A scanned barcode settles an open line for certain, see "Scan the package" in the design.
    private func withScanned(_ line: ReceiptLineDetail) -> ReceiptLineDetail {
        guard isOpen(line), let found = scannedNew[line.id] else { return line }
        var line = line
        line.candidates.removeAll { $0.found?.code == found.code }
        line.candidates.insert(ReceiptCandidate(found: found), at: 0)
        line.level = .sure
        return line
    }

    func isOpen(_ line: ReceiptLineDetail) -> Bool { line.state == nil }

    /// Sure and Likely, ticked to be put in together.
    var ready: [ReceiptLineDetail] {
        items.filter { isOpen($0) && $0.level?.isTicked == true && !unticked.contains($0.id) && product(of: $0) != nil }
    }

    /// Guess and Unknown, and what was unticked.
    var toLookAt: [ReceiptLineDetail] {
        let ready = Set(ready.map(\.id))
        return items.filter { isOpen($0) && !ready.contains($0.id) }
    }

    var done: [ReceiptLineDetail] { items.filter { $0.state == .putIn } }
    var notFood: [ReceiptLineDetail] { items.filter { $0.state == .notFood } }

    /// The best candidate, if it is one of the household's products.
    func product(of line: ReceiptLineDetail) -> Product? { line.candidates.first?.product }

    func count(of line: ReceiptLineDetail) -> Int { counts[line.id] ?? line.count }

    func change(_ line: ReceiptLineDetail, by difference: Int) {
        let count = count(of: line) + difference
        if count <= 0 {
            unticked.insert(line.id)
            counts[line.id] = nil
        } else {
            counts[line.id] = count
        }
    }

    func location(for product: Product) -> UUID? {
        parents[product.id]?.defaultLocationId ?? product.lots.first?.locationId ?? locations.first?.id
    }

    /// What the server knows of a line, as the list shows it.
    func line(_ id: UUID) -> ReceiptLineDetail? { detail?.lines.first { $0.id == id }.map(withScanned) }

    /// The deposit printed under a line, which is shown with it.
    func depositText(of line: ReceiptLineDetail) -> String? {
        guard line.deposit > 0, let detail else { return nil }
        return ReceiptText.money(line.deposit, detail.currency)
    }

    // MARK: Sending

    /// Everything ticked. True if it worked.
    @discardableResult
    func putInReady() async -> Bool {
        let lines = ready.compactMap { line -> ReceiptPutIn.Line? in
            guard let product = product(of: line), let location = location(for: product) else { return nil }
            return ReceiptPutIn.Line(
                lineId: line.id, eventId: UUID(), productId: product.id, locationId: location, count: count(of: line),
                weight: line.grams, expiresOn: nil)
        }
        return await send(ReceiptPutIn(lines: lines))
    }

    /// One line, as chosen on its own page.
    @discardableResult
    func putIn(_ line: ReceiptLineDetail, product: Product, location: UUID, count: Int) async -> Bool {
        await send(ReceiptPutIn(lines: [ReceiptPutIn.Line(
            lineId: line.id, eventId: UUID(), productId: product.id, locationId: location, count: count,
            weight: line.grams, expiresOn: nil)]))
    }

    /// A product that is new for the household, created in this parent product as when sorting out a scan.
    @discardableResult
    func putIn(_ line: ReceiptLineDetail, new found: FoundProduct, in parent: UUID, location: UUID, count: Int) async -> Bool {
        await send(ReceiptPutIn(lines: [ReceiptPutIn.Line(
            lineId: line.id, eventId: UUID(), productId: UUID(), code: found.code, parentId: parent, locationId: location,
            count: count, weight: line.grams, expiresOn: nil)]))
    }

    /// The parent product if adding a new product gives it two products, so its name may need broadening.
    static func parentToRename(parentId: UUID, isNewParent: Bool, api: any TinkeeperAPI) async -> ParentSummary? {
        guard !isNewParent else { return nil }
        guard let before = try? await api.parent(parentId).parent, before.productCount == 1 else { return nil }
        return before
    }

    /// A parent product named on a line's page, created once the line is put in, so that the location it is put
    /// in becomes its default, and nothing is left empty when the line is not. Once, also if putting in fails.
    func createParent(_ parent: ParentRef, for product: ProductInfo, at location: UUID) async -> Bool {
        guard !madeParents.contains(parent.id) else { return true }
        problem = nil
        do {
            _ = try await api.createParent(ParentCreate(
                id: parent.id, name: parent.name, defaultLocationId: location, asksForAmount: product.size?.unit == .pieces))
            madeParents.insert(parent.id)
            return true
        } catch {
            problem = error.localizedDescription
            return false
        }
    }

    /// What adding without a barcode sends with its "add", so that the server marks the line.
    func mark(of line: ReceiptLineDetail) -> ReceiptMark? {
        detail.map { ReceiptMark(lineId: line.id, amount: line.amount, currency: $0.currency.rawValue) }
    }

    /// After the line was put in elsewhere, such as by adding without a barcode.
    func reload() async {
        guard let receipts, let detail else { return }
        _ = await sending { try await receipts.receipt(detail.id) }
    }

    @discardableResult
    func setNotFood(_ isNotFood: Bool, _ line: ReceiptLineDetail) async -> Bool {
        guard let receipts, let detail else { return false }
        return await sending { try await receipts.setNotFood(isNotFood, line: line.id, on: detail.id) }
    }

    private func send(_ request: ReceiptPutIn) async -> Bool {
        guard let receipts, let detail, !request.lines.isEmpty else { return false }
        let counts = Dictionary(request.lines.map { ($0.lineId, $0.count) }) { _, last in last }
        return await sending(counts) { try await receipts.putIn(request, on: detail.id) }
    }

    private func sending(_ counts: [UUID: Int] = [:], _ request: () async throws -> ReceiptDetail) async -> Bool {
        guard !isSending else { return false }
        isSending = true
        problem = nil
        defer { isSending = false }
        do {
            let detail = try await request()
            self.detail = detail
            keepScanned()
            try? collection().saveResult(detail, counts: counts)
            return true
        } catch {
            problem = error.localizedDescription
            return false
        }
    }
}

/// How receipts are put into words.
nonisolated enum ReceiptText {
    /// The price of one item, in cents, rounded to the nearest cent.
    static func each(_ amount: Int, count: Int) -> Int { count > 0 ? (amount + count / 2) / count : amount }

    static func money(_ cents: Int, _ currency: Currency) -> String {
        (Decimal(cents) / 100).formatted(.currency(code: currency.rawValue))
    }

    /// "Banane Chiquita" for `BANANE CHIQUITA`, to be corrected in the name field. Dots of
    /// abbreviations part words, and numbers alone are left out: `GOESS.RADL. 0,00` is "Goess Radl". A dot between
    /// digits stays: `COLA 0.5L` is "Cola 0.5l".
    static func name(of text: String) -> String {
        let characters = Array(text)
        let parted = String(characters.indices.map { index -> Character in
            guard characters[index] == "." else { return characters[index] }
            let isDecimal = index > 0 && index < characters.count - 1 && characters[index - 1].isNumber
                && characters[index + 1].isNumber
            return isDecimal ? "." : " "
        })
        return parted.split(separator: " ").filter { $0.contains(where: \.isLetter) }.map { word in
            word.count <= 2 && word.allSatisfy(\.isLetter) ? String(word) : word.prefix(1).uppercased() + word.dropFirst().lowercased()
        }
        .joined(separator: " ")
    }

    /// What can be looked for: the words of the line, without the dots and numbers of abbreviations.
    static func query(of text: String) -> String {
        text.split { !$0.isLetter }.filter { $0.count > 1 }.joined(separator: " ").lowercased()
    }

    /// "GOESS.RADL.0,00 · 3 matches, 6,39 €", the line under the name.
    static func price(of line: ReceiptLineDetail, _ currency: Currency) -> String {
        if let grams = line.grams, let unit = line.unitPrice {
            let weight = (Double(grams) / 1000).formatted(.number.precision(.fractionLength(3)))
            return String(localized: .receiptWeighed(weight: weight, price: money(unit, currency)))
        }
        if line.count > 1, !line.countFromDeposit {
            return String(localized: .receiptCountTimes(count: line.count, price: money(each(line.amount, count: line.count), currency)))
        }
        return money(line.amount, currency)
    }
}

import Foundation
import Observation

/// Everything that happens between opening and closing the scanner, without the camera and the views.
///
/// Work is done one row after the other, in the order of scanning. Each row holds what the user wants
/// (``ScanRow/target``) and what the server has stored, and sends events until both agree.
///
/// Every scan of an unknown product becomes its own inbox item, sent at once. The inbox has no way to
/// change an item, and waiting to combine scans would lose them if the app was closed.
///
/// Without a connection, scans wait as ``ScanRow/Phase/waiting`` and are looked up once it is back. All rows
/// that are not finished are kept in the ``ScanStore``, also over a restart of the app.
@Observable
final class ScanSession {
    nonisolated enum Mode: String, Codable, CaseIterable { case ask, putIn, takeOut }

    /// Shown over the camera for a moment.
    struct Feedback: Equatable {
        enum Kind { case counted, problem }
        let id: Int
        let kind: Kind
        let text: String
    }

    var mode = Mode.ask
    /// Newest first.
    private(set) var rows: [ScanRow] = []
    private(set) var locations: [Location] = []
    private(set) var feedback: Feedback?
    /// For VoiceOver. `id` changes even if the text does not.
    private(set) var announcement: Feedback?
    /// Goes up with every barcode read.
    private(set) var scanCount = 0
    /// The last lookup did not reach the server. Scans then wait at once, instead of each trying by itself.
    private(set) var isOffline = false

    let api: any TinkeeperAPI
    /// Of what is not sorted out.
    let photos: PackagePhotos
    /// Of the last scan, or of the one the user wants another photo of.
    private var taking: PhotoTaking?
    /// The scanner was opened to add a product to it. For the next unknown product that is sorted out.
    var parentOfNext: ParentSummary?
    /// Nil if nothing is kept on the phone.
    private let local: LocalStore?
    /// The scanner was opened from a receipt: it only puts in, and ticks off its lines.
    let receipt: ReceiptScanning?
    private var parents: [UUID: ParentSummary] = [:]
    /// Where the last scan went, until a date was read or refused for it.
    private var datedNext: ScanRow?
    /// Read for the last scan. Only set if the user says so, as it may be the day it was made.
    private var passedDate: LocalDate?
    /// Read from the label of the last scan. A later date on it may still replace this one.
    private var labelDate: LocalDate?
    /// What ``undoLast()`` goes back to.
    private var changes: [(row: ScanRow, before: ScanRow.Target)] = []
    @ObservationIgnored private var queue: [ScanRow] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var saved: [SavedScan] = []
    /// Left from last time and not looked at yet.
    @ObservationIgnored private var restored: [ScanRow] = []
    /// False if the phone is full, for example.
    private var canSave = true
    @ObservationIgnored private var reconnecting: Task<Void, Never>?
    @ObservationIgnored private var asksAgain = false
    @ObservationIgnored private var isClosed = false
    /// Barcodes that got a photo in this session.
    @ObservationIgnored private var photographed: Set<String> = []
    /// Barcodes that were in the list in this session.
    @ObservationIgnored private var listed: Set<String> = []

    /// Goes on with what is left from last time.
    init(
        api: any TinkeeperAPI, local: LocalStore? = nil, parentOfNext: ParentSummary? = nil,
        receipt: ReceiptScanning? = nil
    ) {
        self.api = api
        self.local = local
        self.receipt = receipt
        if receipt != nil { mode = .putIn }
        photos = PackagePhotos(directory: local?.photos)
        self.parentOfNext = parentOfNext
        saved = local?.scans.load() ?? []
        rows = saved.map(ScanRow.init)
        for row in rows where row.phase == .lookingUp && row.direction != nil { row.phase = .waiting }
        restored = rows
        listed = Set(rows.map { ScannedCode.normalised($0.code) })
    }

    // MARK: State for the views

    var itemCount: Int { rows.reduce(0) { $0 + $1.itemCount } }
    var unsentRows: [ScanRow] { rows.filter(\.isUnsent) }
    /// What is lost by leaving. The rest is sent the next time.
    var rowsToLose: [ScanRow] { unsentRows.filter { !keeps($0) } }
    var hasWaitingRows: Bool { rows.contains(where: \.isHeldBack) }
    /// The next question about which item to take. The oldest comes first.
    var rowChoosingLot: ScanRow? { rows.last { $0.phase == .choosingLot } }
    /// The last scan, if a date the camera sees now belongs to it.
    var awaitsDate: Bool { datedNext?.canGetDate == true }
    /// What the camera should read for the last scan.
    var readingGoal: ReadingGoal? {
        guard let row = datedNext else { return nil }
        if row.canGetLabel { return .label(barcode: row.code) }
        return row.canGetDate ? .date : nil
    }
    /// The camera should also take pictures of the package.
    var takesPhotos: Bool { taking.map { $0.row.needsPhoto != false } ?? false }
    /// How many products would have to be filled in at the end.
    var newProducts: Int { Set(rows.filter { !waitingItems(of: $0).isEmpty }.map(\.code)).count }
    /// To be offered for the last scan.
    var offeredDate: LocalDate? { awaitsDate ? passedDate : nil }
    var canUndo: Bool { changes.contains(where: isUndoable) }

    /// Unknown products of this session that wait in the inbox.
    var waitingItems: [InboxItem] { rows.reversed().flatMap(waitingItems(of:)) }

    func waitingItems(of row: ScanRow) -> [InboxItem] {
        guard row.phase == .counting, row.isUnknown else { return [] }
        return row.inboxItems.map { item in
            InboxItem(
                id: item.id, code: item.code, scans: item.scans, locationId: item.locationId, expiresOn: item.expiresOn,
                info: item.info ?? row.info, userName: item.userName, createdAt: item.createdAt)
        }
    }

    func name(ofLocation id: UUID?) -> String? { locations.first { $0.id == id }?.name }

    // MARK: Actions

    func start() async {
        await loadLocations()
        // Closed before the answer came. What is sent now could not be saved, and would be sent again next time.
        guard !isClosed else { return }
        // Even without a connection, to show what is known by now. Not what was scanned meanwhile, which is on its way.
        for row in restored.reversed() where row.phase == .lookingUp || (row.phase == .counting && row.canWait) { enqueue(row) }
        restored = []
        if !isOffline { sendWaiting() }
    }

    /// The connection may be back. Asks the server once before sending all that waits.
    func reconnect() async {
        guard isOffline || hasWaitingRows, !isClosed else { return }
        if let reconnecting {
            // That question may have gone out before the connection was back.
            asksAgain = true
            return await reconnecting.value
        }
        let task = Task {
            repeat {
                asksAgain = false
                await loadLocations()
            } while asksAgain && isOffline && !isClosed
            reconnecting = nil
            if !isOffline { sendWaiting() }
        }
        reconnecting = task
        await task.value
    }

    /// The scanner is closed. Rows that wait are kept for the next time, all others are dropped.
    func close() {
        isClosed = true
        save(rows.filter(\.canWait))
        taking = nil
        for code in photographed where !rows.contains(where: { $0.code == code && $0.needsPhoto != false }) { photos.remove(code) }
    }

    func scanned(_ code: String, at now: Date = .now) {
        scanCount += 1
        let row = ScanRow(code: code, mode: mode)
        dropPhotoOfRemoved(ScannedCode.normalised(code))
        takePhoto(of: row, at: now)
        rows.insert(row, at: 0)
        datedNext = row
        passedDate = nil
        labelDate = nil
        enqueue(row)
        if isOffline, reconnecting == nil { Task { await reconnect() } }
    }

    /// The camera has read an expiry date. It belongs to the last scan, and only the first one counts,
    /// so that nothing else printed on the package can replace it.
    func dateRead(_ date: LocalDate, hasPassed: Bool = false) {
        guard let row = datedNext, row.canGetDate else { return }
        guard !hasPassed else {
            guard passedDate != date else { return }
            passedDate = date
            announce(.scanExpiredQuestion(date: ScanText.date(date)))
            return
        }
        passedDate = nil
        if row.phase == .counting {
            setExpiry(of: row, to: date)
        } else {
            row.readDate = date
            save()
        }
        // The weight may still be missing.
        datedNext = row.canGetLabel ? row : nil
        let text = ScanText.date(date)
        report(.counted, text, speech: .expiresOn(date: text))
    }

    /// The camera has read more of the label of the last scan. It is only filled into the form, where everything can
    /// be changed.
    func labelRead(_ found: LabelVote.Found) {
        guard let row = datedNext, row.canGetLabel else { return }
        if !found.text.isEmpty { row.labelText = found.text }
        var news: [(text: String, speech: String)] = []
        if row.readWeight == nil, let weight = found.weight {
            row.readWeight = weight
            let text = StockText.weight(weight)
            news.append((text, String(localized: .scanAnnounceWeight(weight: text))))
        }
        if let date = found.expiresOn, date != row.readDate, row.readDate == nil || row.readDate == labelDate {
            row.readDate = date
            labelDate = date
            passedDate = nil
            let text = ScanText.date(date)
            news.append((text, String(localized: .expiresOn(date: text))))
        } else if let date = found.passedOn, found.expiresOn == nil, row.readDate == nil {
            dateRead(date, hasPassed: true)
        }
        guard !news.isEmpty else { return }
        save()
        if !row.canGetLabel { datedNext = nil }
        report(.counted, news.map(\.text).joined(separator: ", "))
        announce(news.map(\.speech).joined(separator: ", "))
    }

    // MARK: Photos

    /// A product that was removed from the list and is scanned again starts without a photo. It is not dropped earlier,
    /// as removing can be undone. One from before this session belongs to what waits in the inbox.
    private func dropPhotoOfRemoved(_ code: String) {
        let isKnown = !listed.insert(code).inserted
        guard isKnown, !rows.contains(where: { ScannedCode.normalised($0.code) == code && $0.needsPhoto != false }) else { return }
        photos.remove(code)
    }

    private func takePhoto(of row: ScanRow, at now: Date) {
        let last = taking
        taking = PhotoTaking(row: row, at: now)
        guard var last, last.row.code != row.code, let front = last.giveAway(at: now) else { return }
        if let own = last.photo, last.row.needsPhoto == true { photos.save(own, for: last.row.code) }
        _ = taking?.add(front)
    }

    /// The camera has taken a picture, which it does all the time while ``takesPhotos``.
    func photoTaken(_ photo: PackagePhoto) {
        guard let current = taking, !current.isTooEarly(photo) else { return }
        guard current.row.needsPhoto != false, !current.isOver(at: photo.takenAt) else { taking = nil; return }
        guard taking?.add(photo) == true else { return }
        keepPhoto()
    }

    /// Only once it is known that it is needed, so that nothing is written for all other scans.
    private func keepPhoto() {
        guard let taking, let photo = taking.photo else { return }
        switch taking.row.needsPhoto {
        case nil: break
        case true?:
            // After another scan the newer one counts, but the side with the barcode does not replace a front.
            guard photo.isFront || photos[taking.row.code]?.isFront != true else { return }
            photos.save(photo, for: taking.row.code)
            photographed.insert(taking.row.code)
        case false?: self.taking = nil
        }
    }

    /// The user does not like the one there is.
    func retakePhoto(of row: ScanRow, at now: Date = .now) {
        photos.remove(row.code)
        taking = PhotoTaking(row: row, at: now, isAsked: true)
    }

    func useOfferedDate() {
        if let offeredDate { dateRead(offeredDate) }
    }

    func choose(_ direction: ScanRow.Direction, for row: ScanRow) {
        guard row.phase == .asking else { return }
        row.direction = direction
        row.mayHaveBeenSent = false
        row.notice = nil
        // Time may have passed, and the lots have to be current.
        if direction == .takeOut, !row.isUnknown { row.needsLookup = true }
        row.phase = .lookingUp
        enqueue(row)
    }

    /// The answer to ``ScanRow/Phase/whichLine``: it is this line, which is ticked off and remembered.
    func choose(_ line: ReceiptLineDetail, for row: ScanRow) {
        guard row.phase == .whichLine, let receipt, receipt.isOpen(line.id) else { return }
        guard let product = row.product else { return give(row, to: line, of: receipt) }
        tie(row, to: line, of: receipt, product: product)
        row.phase = .lookingUp
        enqueue(row)
    }

    /// The answer to ``ScanRow/Phase/whichLine`` or ``ScanRow/Phase/fromReceipt``: count it as usual.
    func countBesidesReceipt(_ row: ScanRow) {
        guard row.phase == .whichLine || row.phase == .fromReceipt else { return }
        if row.phase == .whichLine, let product = row.product { receipt?.countBesides(product) }
        if row.phase == .whichLine, row.product == nil { receipt?.countBesides(code: row.code) }
        row.isOneMore = row.phase == .fromReceipt
        row.isBesidesReceipt = true
        row.receiptCount = nil
        row.phase = .lookingUp
        enqueue(row)
    }

    /// A barcode new for the household goes to the line, where it is sorted out, and not to the inbox.
    private func give(_ row: ScanRow, to line: ReceiptLineDetail, of receipt: ReceiptScanning) {
        let lookup = row.lookup
        receipt.choose(
            FoundProduct(code: row.code, info: lookup?.info ?? ProductInfo(), suggestedParent: lookup?.suggestedParent),
            for: line, by: row.id)
        row.newLine = (line.id, line.text)
        row.phase = .forLine
        announce(.scanForLine(line: line.text))
    }

    private func tie(_ row: ScanRow, to line: ReceiptLineDetail, of receipt: ReceiptScanning, product: Product) {
        row.receiptMark = receipt.mark(of: line)
        row.receiptCount = receipt.count(of: line)
        row.receiptGrams = line.grams
        receipt.tick(line, with: product, by: row.id)
    }

    func choose(_ lot: Lot, for row: ScanRow) {
        guard row.phase == .choosingLot else { return }
        let (counted, rest) = take(from: lot, for: row)
        enqueue(counted)
        if let rest { enqueue(rest) }
    }

    /// The question which item to take was closed without an answer.
    func cancelLotChoice(for row: ScanRow) {
        guard row.phase == .choosingLot else { return }
        if row.mode == .ask, row.leftover == nil {
            row.direction = nil
            row.phase = .asking
        } else {
            rows.removeAll { $0 === row }
        }
        save()
    }

    func changeCount(of row: ScanRow, by difference: Int) {
        if row.phase == .waiting {
            let count = row.waitingCount + difference
            guard count > 0 else { return forget(row) }
            if row.leftover != nil { row.leftover = count } else { row.scans = count }
            return save()
        }
        let count = max(0, row.target.count + difference)
        guard row.phase == .counting, count != row.target.count else { return }
        change(row) { $0.count = count }
        row.leavesWhenEmpty = count == 0
        enqueue(row)
    }

    func setPlace(of row: ScanRow, to place: ScanRow.Place) {
        guard row.phase == .counting, row.target.place != nil else { return }
        if place.expiresOn != nil { row.asksForExpiry = false }
        if place.weight != nil { row.asksForWeight = false }
        guard row.target.place != place else { return }
        change(row) { $0.place = place }
        enqueue(row)
    }

    /// Nil if the user does not want to give a date.
    func setExpiry(of row: ScanRow, to date: LocalDate?) {
        if datedNext === row { datedNext = nil }
        if row.phase == .waiting, row.direction == .putIn {
            row.readDate = date
            return save()
        }
        guard row.phase == .counting, row.direction == .putIn else { return }
        if date == nil { row.asksForExpiry = false }
        if var place = row.target.place {
            place.expiresOn = date
            setPlace(of: row, to: place)
        } else if row.isUnknown, row.target.waitingExpiry != date {
            change(row) { $0.waitingExpiry = date }
            enqueue(row)
        }
    }

    /// Nil if the user does not want to give a weight. All items of the row get it.
    func setWeight(of row: ScanRow, to grams: Int?) {
        guard row.phase == .counting, row.direction == .putIn, var place = row.target.place else { return }
        if grams == nil { row.asksForWeight = false }
        place.weight = grams
        setPlace(of: row, to: place)
    }

    func sendAgain(_ row: ScanRow) {
        if case .failed = row.phase { row.phase = .lookingUp }
        row.failure = nil
        isOffline = false
        enqueue(row)
    }

    func sendAllAgain() {
        for row in rows.reversed() where row.hasFailed { sendAgain(row) }
        sendWaiting()
    }

    private func sendWaiting() {
        guard !isClosed else { return }
        isOffline = false
        for row in rows.reversed() where row.canWait {
            if row.phase == .waiting { row.phase = .lookingUp }
            row.failure = nil
            enqueue(row)
        }
    }

    func undoLast() {
        while let change = changes.popLast() {
            guard isUndoable(change) else { continue }
            retarget(change.row, to: change.before)
            change.row.leavesWhenEmpty = change.before.count == 0
            // Taking away its last item has removed it.
            if !rows.contains(where: { $0 === change.row }) { rows.insert(change.row, at: 0) }
            announce(.scanAnnounceUndone(product: ScanText.title(of: change.row)))
            enqueue(change.row)
            return
        }
    }

    func remove(_ row: ScanRow) {
        guard row.canBeRemoved else { return }
        forget(row)
    }

    /// Takes back all that the row did, and then the row itself. It stays if the server does not answer.
    /// ``undoLast()`` brings it back.
    func discard(_ row: ScanRow) {
        guard row.phase == .counting else { return remove(row) }
        guard row.target.count > 0 || !row.isUpToDate else { return forget(row) }
        if row.target.count > 0 { change(row) { $0.count = 0 } }
        row.leavesWhenEmpty = true
        enqueue(row)
    }

    /// An unknown product has been sorted out, or a shop's own barcode has been added by hand.
    /// `count` is what went into the stock, and `productId` the product it went to. Rows with the same
    /// barcode, which have other dates, were sorted out together with it.
    func markSorted(
        _ row: ScanRow, as text: String, count: Int = 0, weight: Int? = nil, productId: UUID? = nil,
        parent: ParentRef? = nil
    ) {
        for other in rows where other !== row && !row.inboxItems.isEmpty && isWaiting(other, code: row.code) {
            finish(other, as: text, count: 0, productId: productId, parent: parent)
        }
        row.sortedWeight = weight
        finish(row, as: text, count: count, productId: productId, parent: parent)
    }

    /// Put in without a barcode: for the row with a shop's own barcode, or for a new one.
    func markAdded(_ added: AddedItems, for scanned: ScanRow?) {
        let product = added.product
        let row = scanned ?? ScanRow(code: "", mode: .putIn)
        if scanned == nil {
            row.product = product
            rows.insert(row, at: 0)
        }
        markSorted(
            row, as: product.parent.name, count: added.count, weight: added.weight, productId: product.id,
            parent: product.parent)
    }

    private func isWaiting(_ row: ScanRow, code: String) -> Bool {
        row.phase == .counting && row.isUnknown && row.code == code
    }

    private func finish(_ row: ScanRow, as text: String, count: Int, productId: UUID?, parent: ParentRef?) {
        changes.removeAll { $0.row === row }
        row.inboxItems = []
        row.target.count = count
        row.sortedProductId = productId
        row.sortedParent = parent
        row.phase = .sorted(text)
    }

    /// Products were deleted on a page over the scanner, which may not be the one of their rows, after a merge.
    func refresh(deletedParents: Set<UUID>, deletedProducts: Set<UUID>, besides opened: UUID) async {
        await refresh(opened)
        let parents = rows.filter { $0.product.map { deletedProducts.contains($0.id) } ?? false }.compactMap(\.parent?.id)
        for id in deletedParents.union(parents).subtracting([opened]) { await refresh(id) }
    }

    /// The page of a parent product was open, where anything about it may have changed, also what is part of it.
    func refresh(_ parentId: UUID) async {
        guard !isOffline else { return }
        var products: [String: Product] = [:], unknown: [String: BarcodeLookup] = [:]
        parents = [:]
        // Again if something was sent meanwhile, as the answers may be older than that.
        repeat {
            await idle()
            for code in Set(rows.filter { $0.parent?.id == parentId }.map(\.code)) where !code.isEmpty {
                guard let lookup = try? await api.lookUp(code) else { continue }
                products[code] = lookup.product
                unknown[code] = lookup.product == nil ? lookup : nil
            }
            await refreshSorted(of: parentId, known: products)
            for id in Set(products.values.map(\.parent.id)) { _ = try? await parent(id) }
        } while worker != nil
        for row in rows where row.product?.parent.id == parentId {
            if let lookup = unknown[row.code] { markDeleted(row, lookup) }
        }
        await refreshParentOfNext(parentId)
        for row in rows where row.parent?.id == parentId {
            guard let product = products[row.code] else { continue }
            if row.product != nil { row.product = product }
            if let parent = parents[product.parent.id] {
                row.canBeWeighed = parent.asksForWeight(ofSize: product.info.size)
            }
            if row.sortedParent != nil { row.sortedParent = product.parent }
            if let lot = row.lot {
                row.lot = product.lots.first { $0.id == lot.id } ?? row.lot
                if !product.lots.contains(where: { $0.id == lot.id }) { row.lot?.count = 0 }
            }
        }
        // Also of those its products went to.
        for row in rows where row.total != nil {
            if let parent = row.product.flatMap({ parents[$0.parent.id] }) { row.total = parent.count }
        }
    }

    /// Its product is gone, and its barcode free again. What is still open starts over as something unknown.
    private func markDeleted(_ row: ScanRow, _ lookup: BarcodeLookup) {
        switch row.phase {
        case .asking, .waiting, .whichLine, .fromReceipt, .forLine:
            row.lookup = lookup
            row.product = nil
        case .choosingLot, .counting, .notInStock:
            changes.removeAll { $0.row === row }
            if datedNext === row { datedNext = nil }
            (row.pending, row.failure, row.notice) = (nil, nil, nil)
            row.phase = .deleted
        case .lookingUp, .failed, .shopInternal, .sorted, .deleted: break
        }
        save()
    }

    private func refreshParentOfNext(_ parentId: UUID) async {
        guard parentOfNext?.id == parentId else { return }
        do {
            _ = try await api.parent(parentId)
        } catch APIError.rejected(code: "not_found", message: _) {
            if parentOfNext?.id == parentId { parentOfNext = nil }
        } catch {}
    }

    /// What was added by hand cannot be looked up by a barcode. If it is not part of this parent product any more,
    /// its row leads nowhere rather than to the wrong page.
    private func refreshSorted(of parentId: UUID, known: [String: Product]) async {
        let sorted = rows.filter { $0.sortedParent?.id == parentId && $0.sortedProductId != nil && known[$0.code] == nil }
        guard !sorted.isEmpty else { return }
        let detail: ParentDetail?
        do {
            detail = try await api.parent(parentId)
        } catch APIError.rejected(code: "not_found", message: _) {
            detail = nil
        } catch {
            return
        }
        for row in sorted {
            row.sortedParent = detail?.products.first { $0.id == row.sortedProductId }?.parent
        }
    }

    /// Waits until everything sent has been answered.
    func idle() async {
        while let worker { await worker.value }
    }

    // MARK: Work, in order

    private func enqueue(_ row: ScanRow) {
        guard !isClosed else { return }
        if !queue.contains(where: { $0 === row }) { queue.append(row) }
        save()
        guard worker == nil else { return }
        // Keeps the session alive until everything is sent, even if the scanner is closed.
        worker = Task {
            while !queue.isEmpty {
                let row = queue.removeFirst()
                switch row.phase {
                case .lookingUp:
                    await lookUp(row)
                    if row.product != nil { photos.remove(row.code) }
                    keepPhoto()
                case .counting: await send(row)
                default: break
                }
                save()
            }
            worker = nil
        }
    }

    private func lookUp(_ row: ScanRow) async {
        // Counted with another row, or removed.
        guard rows.contains(where: { $0 === row }) else { return }
        guard !isOffline else { return await wait(row) }
        do {
            if row.needsLookup {
                let lookup = try await api.lookUp(row.code)
                row.code = lookup.code
                row.lookup = lookup
                row.product = lookup.product
                row.total = nil
                row.needsLookup = false
            }
            if locations.isEmpty { await loadLocations() }
            if row.lookup?.status == .shopInternal {
                row.phase = .shopInternal
                report(.problem, String(localized: .scanShopOnlyShort), speech: .scanShopOnly)
                return
            }
            switch row.direction {
            case nil: ask(row)
            case .putIn: try await putIn(row)
            case .takeOut: await takeOut(row)
            }
        } catch APIError.unreachable where local != nil {
            isOffline = true
            await wait(row)
        } catch {
            row.phase = .failed(error.localizedDescription)
            report(
                .problem, String(localized: .scanNotStored),
                speech: .scanNotStoredReason(reason: error.localizedDescription))
        }
    }

    /// Keeps it for later, with what the phone knows about it.
    private func wait(_ row: ScanRow) async {
        row.needsLookup = true
        if let known = await local?.copy.lookUp(row.code) {
            row.code = known.lookup.code
            row.lookup = known.lookup
            row.product = known.lookup.product
            row.asksForExpiry = known.parent.asksForExpiry
        }
        // Removed meanwhile, or the connection is back.
        guard rows.contains(where: { $0 === row }) else { return }
        guard isOffline else { return enqueue(row) }
        guard let direction = row.direction else { return ask(row) }
        let count = row.scannedItems
        if row.leftover == nil, let same = rows.first(where: {
            $0.phase == .waiting && $0.code == row.code && $0.direction == direction && $0.readDate == row.readDate
                && $0.readWeight == row.readWeight
                && $0.leftover == nil
        }) {
            same.scans += row.scans
            replace(row, with: same)
        } else {
            row.phase = .waiting
        }
        guard row.isNew else { return }
        row.isNew = false
        report(.counted, direction == .putIn ? "+\(count)" : "−\(count)", speech: .scanWaitingHint)
    }

    private func ask(_ row: ScanRow) {
        if let same = rows.first(where: {
            $0.phase == .asking && $0.code == row.code && $0.readDate == row.readDate
                && $0.readWeight == row.readWeight && $0.leftover == nil
        }), row.leftover == nil {
            same.scans += row.scans
            replace(row, with: same)
        } else {
            row.phase = .asking
        }
        announce(.scanAnnounceAsk(product: ScanText.title(of: row)))
    }

    private func putIn(_ row: ScanRow) async throws {
        if let receipt, row.isUnknown, !row.isBesidesReceipt, !row.code.isEmpty {
            // New for the household: sorted out on the receipt's line, unless it is not on it.
            if receipt.codesBesides.contains(row.code) {
                row.isBesidesReceipt = true
            } else if let line = receipt.line(forNew: row.code) {
                return give(row, to: line, of: receipt)
            } else if let same = rows.first(where: { $0 !== row && $0.phase == .forLine && $0.code == row.code }) {
                replace(row, with: same)
                return announce(.scanForLine(line: same.newLine?.text ?? ""))
            } else if let line = receipt.line(takenBy: row.code) {
                row.newLine = (line.id, line.text)
                row.phase = .forLine
                return announce(.scanForLine(line: line.text))
            } else {
                if let same = rows.first(where: { $0 !== row && $0.phase == .whichLine && $0.isUnknown && $0.code == row.code }) {
                    same.scans += row.scans
                    replace(row, with: same)
                } else {
                    row.phase = .whichLine
                }
                return announce(.scanWhichLine)
            }
        }
        if let receipt, let product = row.product, row.receiptMark == nil, !row.isBesidesReceipt {
            // Each line counts once: a further scan of it, or a scan of what is not on it, waits for an answer. Further
            // scans of the same product share that row.
            if receipt.besides.contains(product.id) {
                row.isBesidesReceipt = true
            } else if let line = receipt.line(for: product) {
                tie(row, to: line, of: receipt, product: product)
            } else if !receipt.tickedLines(of: product).isEmpty {
                let count = receipt.countPutIn(of: product)
                row.receiptCount = count
                if let same = rows.first(where: { $0 !== row && $0.phase == .fromReceipt && $0.product?.id == product.id }) {
                    same.receiptCount = count
                    replace(row, with: same)
                } else {
                    row.phase = .fromReceipt
                }
                return announce(.scanFromReceipt(count: count))
            } else {
                if let same = rows.first(where: { $0 !== row && $0.phase == .whichLine && $0.product?.id == product.id }) {
                    same.scans += row.scans
                    replace(row, with: same)
                } else {
                    row.phase = .whichLine
                }
                return announce(.scanWhichLine)
            }
        }
        var place: ScanRow.Place?
        if let product = row.product {
            let parent = try await parent(product.parent.id)
            place = .init(locationId: parent.defaultLocationId, expiresOn: row.readDate)
            row.asksForExpiry = parent.asksForExpiry && row.readDate == nil
            row.canBeWeighed = parent.asksForWeight(ofSize: product.info.size)
            // The receipt's weight, as when its lines are put in together.
            if row.canBeWeighed, let grams = row.receiptGrams { place?.weight = grams }
            row.asksForWeight = row.canBeWeighed && place?.weight == nil
            // A receipt line is one row, whatever was scanned for it.
            if row.canBeWeighed, row.receiptMark == nil { separate(row) }
        }
        let waitingExpiry = row.product == nil ? row.readDate : nil
        // A row whose location, date or weight was changed is about other items than this one. What is weighed never
        // shares one, as each of them has its own weight.
        // A row of a receipt line sends that line with its first "add", which another row may have sent already.
        let same = row.canBeWeighed || row.receiptMark != nil ? nil : rows.first {
            $0.phase == .counting && $0.direction == .putIn && $0.product?.id == row.product?.id && $0.receiptMark == nil
                && (row.product != nil || $0.code == row.code) && $0.target.place == place
                && $0.target.waitingExpiry == waitingExpiry
        }
        let count = row.scannedItems
        if let same {
            replace(row, with: same)
        } else {
            row.phase = .counting
            row.target.place = place
            row.target.waitingExpiry = waitingExpiry
        }
        let counted = same ?? row
        change(counted) { $0.count += count }
        report(.counted, "+\(count)")
        await send(counted)
    }

    /// Scans that were counted together before it was known that each of them has its own weight.
    private func separate(_ row: ScanRow) {
        guard row.scans > 1, row.leftover == nil else { return }
        let others = (1..<row.scans).map { _ in
            let other = ScanRow(code: row.code, mode: row.mode)
            other.direction = .putIn
            other.readDate = row.readDate
            other.isNew = false
            return other
        }
        row.scans = 1
        rows.insert(contentsOf: others, at: rows.firstIndex { $0 === row } ?? 0)
        others.forEach(enqueue)
    }

    private func takeOut(_ row: ScanRow) async {
        let lots = row.product?.lots ?? []
        if lots.isEmpty {
            row.phase = .notInStock
            report(
                .problem, String(localized: .scanNotInStock),
                speech: .scanAnnounceNotInStock(product: ScanText.title(of: row)))
        } else if let product = row.product, let lot = LotChooser.onlyChoice(in: [product]) {
            let (counted, rest) = take(from: lot, for: row)
            await send(counted)
            if let rest { enqueue(rest) }
        } else {
            row.phase = .choosingLot
        }
    }

    /// The row that now counts it, and a new one if the lot does not cover everything. That one is looked
    /// up again, and only after the first was sent.
    private func take(from lot: Lot, for row: ScanRow) -> (counted: ScanRow, rest: ScanRow?) {
        let wanted = row.scannedItems
        let count = min(wanted, lot.count)
        let same = rows.first { $0.phase == .counting && $0.direction == .takeOut && $0.lot?.id == lot.id }
        if let same {
            replace(row, with: same)
        } else {
            row.lot = lot
            row.phase = .counting
        }
        let counted = same ?? row
        change(counted) { $0.count += count }
        report(.counted, "−\(count)")
        guard wanted > count else { return (counted, nil) }
        let rest = ScanRow(code: row.code, mode: row.mode)
        rest.direction = .takeOut
        rest.leftover = wanted - count
        rows.insert(rest, at: 0)
        return (counted, rest)
    }

    private func send(_ row: ScanRow) async {
        row.failure = nil
        if let receipt, row.isLineDone, let product = row.product, row.stored.isEmpty {
            // Sent again after somebody else put its line in: the next line with the same text, if one is open,
            // or else not on the receipt. The line that is done stays ticked. The refused "add" was not made.
            row.isLineDone = false
            row.pending = nil
            if let line = receipt.line(for: product) {
                tie(row, to: line, of: receipt, product: product)
                row.target.count = receipt.count(of: line)
            } else {
                row.receiptMark = nil
                row.receiptCount = nil
                row.receiptGrams = nil
                row.isBesidesReceipt = true
                row.target.count = row.scannedItems
            }
        } else if let receipt, let mark = row.receiptMark, let product = row.product, row.stored.isEmpty,
                  row.target.count > 0, !receipt.isTicked(mark.lineId, by: row.id) {
            // Brought back after its line was opened again: it ticks the line off once more, if it is still open.
            if let line = receipt.line(mark.lineId), receipt.isOpen(line.id) {
                receipt.tick(line, with: product, by: row.id)
            } else {
                row.receiptMark = nil
                row.receiptCount = nil
                row.isBesidesReceipt = true
            }
        }
        while let step = row.pending ?? row.nextStep() {
            row.pending = step
            row.wasRefused = false
            // If the app is closed before the answer, the same request has to be sent again.
            save()
            do {
                try await perform(step, for: row)
                row.pending = nil
            } catch let APIError.rejected(code, message) {
                if code == "line_done" { row.isLineDone = true }
                if isAlreadyDone(step, code: code) {
                    if case .leaveInbox = step, code == "already_resolved", row.storedCount <= row.target.count {
                        // It was to get another date, but is in the stock by now. Do not add it twice.
                        row.target.count -= 1
                        row.notice = String(localized: .scanAlreadySorted)
                    }
                    settle(step, for: row, lotId: nil)
                    row.pending = nil
                } else if takeBack(step, for: row, because: message) {
                    row.pending = nil
                } else {
                    row.wasRefused = true
                    fail(row, code == "line_done" ? String(localized: .scanLineDone) : message)
                    return
                }
            } catch {
                fail(row, error.localizedDescription)
                return
            }
        }
        if let mark = row.receiptMark, row.stored.isEmpty, row.target.count == 0 {
            // Undone, which opened the line again. The mark stays, for undoing this.
            receipt?.untick(mark.lineId, by: row.id)
        }
        if row.leavesWhenEmpty, row.target.count == 0 {
            // Its changes stay, so that they can still be undone.
            rows.removeAll { $0 === row }
        } else if row.notice == nil {
            announce(ScanText.outcome(of: row))
        }
    }

    private func perform(_ step: ScanRow.Step, for row: ScanRow) async throws {
        switch step {
        case let .event(request, _):
            let result = try await api.send(request)
            // Only the counts in the answer are used: what was stored is known from the request.
            let lot = result.lots.first { $0.productId == row.product?.id } ?? result.lots.first
            settle(step, for: row, lotId: lot?.id)
            absorb(result)
            row.total = result.parent.count
        case let .enterInbox(request):
            row.inboxItems.append(try await api.addToInbox(request))
            settle(step, for: row, lotId: nil)
        case let .leaveInbox(id):
            try await api.discardInboxItem(id)
            settle(step, for: row, lotId: nil)
        }
    }

    private func settle(_ step: ScanRow.Step, for row: ScanRow, lotId: UUID?) {
        switch step {
        case let .event(.undo(_, eventId), _):
            row.stored.removeAll { $0.id == eventId }
        case let .event(request, delta):
            if case let .add(_, _, locationId, expiresOn, weight, _, _) = request, row.direction == .putIn {
                row.storedPlace = .init(locationId: locationId, expiresOn: expiresOn, weight: weight)
            }
            row.stored.append(.init(id: request.id, delta: delta, lotId: lotId))
        case let .enterInbox(request):
            row.storedWaitingExpiry = request.expiresOn
            row.stored.append(.init(id: request.id, delta: 1))
        case let .leaveInbox(id):
            row.stored.removeAll { $0.id == id }
            row.inboxItems.removeAll { $0.id == id }
        }
    }

    /// Somebody else has undone or removed it.
    private func isAlreadyDone(_ step: ScanRow.Step, code: String) -> Bool {
        switch step {
        case .event(.undo, _): code == "already_undone"
        case .leaveInbox: code == "not_found" || code == "already_resolved"
        default: false
        }
    }

    /// Gives up a change the server refuses, if what was there before still is. False if items the user
    /// has put in would be missing, which must stay visible.
    private func takeBack(_ step: ScanRow.Step, for row: ScanRow, because message: String) -> Bool {
        if case .event(.undo, _) = step, row.storedPlace != row.target.place {
            // Items already undone are added again at the old place.
            row.target.place = row.storedPlace
        } else if case let .event(_, delta) = step, delta < 0 || (row.direction == .takeOut && row.storedCount > 0) {
            row.target.count = row.storedCount
        } else {
            return false
        }
        row.leavesWhenEmpty = false
        row.notice = message
        report(.problem, String(localized: .scanNotChanged), speech: .scanNotChangedReason(reason: message))
        return true
    }

    private func fail(_ row: ScanRow, _ message: String) {
        row.failure = message
        report(
            .problem, String(localized: .scanNotStored),
            speech: .scanAnnounceNotStored(product: ScanText.title(of: row), reason: message))
    }

    // MARK: Helpers

    private func change(_ row: ScanRow, _ edit: (inout ScanRow.Target) -> Void) {
        changes.append((row, row.target))
        var target = row.target
        edit(&target)
        row.leavesWhenEmpty = false
        retarget(row, to: target)
    }

    private func retarget(_ row: ScanRow, to target: ScanRow.Target) {
        row.target = target
        row.notice = nil
        // What was refused has no effect. Anything else may have arrived and has to be settled first.
        if row.wasRefused {
            row.pending = nil
            row.wasRefused = false
        }
    }

    private func isUndoable(_ change: (row: ScanRow, before: ScanRow.Target)) -> Bool {
        change.row.phase == .counting && change.row.target != change.before
    }

    private func replace(_ row: ScanRow, with other: ScanRow) {
        if datedNext === row { datedNext = other }
        if let taking, taking.row === row { self.taking = PhotoTaking(taking, in: other) }
        rows.removeAll { $0 === row || $0 === other }
        rows.insert(other, at: 0)
    }

    private func forget(_ row: ScanRow) {
        if taking?.row === row { taking = nil }
        // Its line was ticked off, but nothing went into the stock.
        if let mark = row.receiptMark, row.stored.isEmpty, !row.isLineDone { receipt?.untick(mark.lineId, by: row.id) }
        if let line = row.newLine { receipt?.release(line.id, by: row.id) }
        rows.removeAll { $0 === row }
        changes.removeAll { $0.row === row }
        save()
    }

    private func keeps(_ row: ScanRow) -> Bool { local != nil && canSave && row.canWait }

    /// After every change of a row that is not finished.
    private func save() {
        guard !isClosed else { return }
        save(unsentRows)
    }

    private func save(_ rows: [ScanRow]) {
        guard let local else { return }
        let new = rows.map(\.saved)
        guard new != saved || !canSave else { return }
        do {
            try local.scans.save(new)
            saved = new
            canSave = true
        } catch {
            canSave = false
        }
    }

    private func loadLocations() async {
        do {
            locations = try await api.stock().locations
            isOffline = false
        } catch {
            if local != nil, (error as? APIError)?.isUnreachable == true { isOffline = true }
            if locations.isEmpty, let stock = await local?.copy.stock { locations = stock.value.locations }
        }
    }

    private func parent(_ id: UUID) async throws -> ParentSummary {
        if let known = parents[id] { return known }
        let parent = try await api.parent(id).parent
        parents[id] = parent
        return parent
    }

    /// Brings the other rows about the same products up to date.
    private func absorb(_ result: EventResult) {
        if parents[result.parent.id] != nil { parents[result.parent.id] = result.parent }
        for row in rows {
            if row.product?.parent.id == result.parent.id, row.total != nil { row.total = result.parent.count }
            for lot in result.lots where lot.productId == row.product?.id {
                row.product?.lots.removeAll { $0.id == lot.id }
                if lot.count > 0 { row.product?.lots.append(lot) }
                if row.lot?.id == lot.id { row.lot = lot }
            }
        }
    }

    private func report(_ kind: Feedback.Kind, _ text: String, speech: LocalizedStringResource? = nil) {
        feedback = Feedback(id: (feedback?.id ?? 0) + 1, kind: kind, text: text)
        if let speech { announce(String(localized: speech)) }
    }

    private func announce(_ text: LocalizedStringResource) { announce(String(localized: text)) }

    private func announce(_ text: String) {
        announcement = Feedback(id: (announcement?.id ?? 0) + 1, kind: .counted, text: text)
    }
}

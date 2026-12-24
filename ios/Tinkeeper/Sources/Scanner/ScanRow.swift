import Foundation
import Observation

/// One line of the scan list. ``ScanSession`` changes it, the views only read it.
@Observable
final class ScanRow: Identifiable {
    nonisolated enum Direction: String, Codable { case putIn, takeOut }

    enum Phase: Equatable {
        case lookingUp
        /// There is no connection. Kept on the phone and looked up later. What is known of the product comes from
        /// the ``OfflineCopy``.
        case waiting
        /// Could not be looked up. Nothing was sent.
        case failed(String)
        /// Put in or take out?
        case asking
        /// Which item?
        case choosingLot
        /// In the list with a count, which ``ScanSession`` keeps in line with the server.
        case counting
        case notInStock
        case shopInternal
        /// Was unknown and has been sorted out since. Says where it went.
        case sorted(String)
        /// Was counted, and its product was deleted since.
        case deleted
        /// Scanned for a receipt, but it matches none of its open lines. Nothing goes into the stock before the
        /// user says which line it is, or that it is not on the receipt.
        case whichLine
        /// Scanned for a receipt, whose line for this product was ticked off in this scanner already. Nothing is
        /// added unless the user wants one more.
        case fromReceipt
        /// New for the household, and scanned for a line of the receipt, where it is sorted out.
        case forLine
    }

    nonisolated struct Place: Codable, Equatable {
        var locationId: UUID
        var expiresOn: LocalDate?
        /// Of one item, in grams.
        var weight: Int?
    }

    /// What the user wants. The server's state follows it step by step.
    nonisolated struct Target: Codable, Equatable {
        var count = 0
        /// Only for known products being put in.
        var place: Place?
        /// Only for unknown products, which have no place yet.
        var waitingExpiry: LocalDate?
    }

    /// An event, or an inbox item, that the server has and that has not been undone.
    nonisolated struct Stored: Codable, Equatable {
        let id: UUID
        /// Change to the row's count, so taking out is positive in a "take out" row.
        let delta: Int
        var lotId: UUID?
    }

    nonisolated enum Step: Codable, Equatable {
        case event(EventRequest, delta: Int)
        case enterInbox(InboxCreate)
        case leaveInbox(UUID)
    }

    enum Status: Equatable { case sending, stored, failed(String) }

    let id = UUID()
    /// The mode when it was scanned, which stays valid if the mode changes meanwhile.
    let mode: ScanSession.Mode

    /// Empty if it was added without one.
    var code: String
    var phase = Phase.lookingUp
    var direction: Direction?
    var scans: Int
    /// Items one lot could not cover, to be taken from another.
    var leftover: Int?
    var lookup: BarcodeLookup?
    var needsLookup = true
    /// Nothing was said about this scan yet.
    @ObservationIgnored var isNew = true

    var product: Product?
    var target = Target()
    /// The one being taken from.
    var lot: Lot?
    var asksForExpiry = false
    /// Whether its items can have a weight, which depends on the parent product and the size.
    var canBeWeighed = false
    /// Until there is a weight, or the user does not want to give one.
    var asksForWeight = false
    /// Read from the package before it was put in.
    var readDate: LocalDate?
    /// Read from a shop's label, of one item in grams, for the form that opens with "Add by hand".
    var readWeight: Int?
    /// The lines of that label, which may contain the name.
    @ObservationIgnored var labelText: [String]?
    /// The parent product's total, as of the last answer.
    var total: Int?

    var stored: [Stored] = []
    var storedPlace: Place?
    var storedWaitingExpiry: LocalDate?
    var inboxItems: [InboxItem] = []
    /// Where it went once it was sorted out.
    var sortedProductId: UUID?
    var sortedParent: ParentRef?
    var sortedWeight: Int?
    /// Being sent, or failed. Sent again unchanged, because it may have arrived.
    var pending: Step?
    /// The server refused `pending`, so it certainly has no effect.
    var wasRefused = false
    var failure: String?
    /// Why a change was taken back.
    var notice: String?
    var leavesWhenEmpty = false
    /// How far it got is not known any more, so it is not sent without asking.
    var mayHaveBeenSent = false
    /// The line of the receipt it was ticked off on, see ``ReceiptScanning``. Its first "add" marks the line.
    var receiptMark: ReceiptMark?
    /// The count of that line, which counts instead of the scans and of `itemsPerScan`. For ``Phase/fromReceipt``
    /// what was put in already.
    var receiptCount: Int?
    /// Counted as usual although the scanner belongs to a receipt: one more, or not on it.
    var isBesidesReceipt = false
    /// "Put in one more", which is one item, whatever a scan stands for.
    var isOneMore = false
    /// Of the receipt line, for a product that is weighed.
    var receiptGrams: Int?
    /// The server said the line was put in already, elsewhere. It stays done when the row goes.
    var isLineDone = false
    /// For ``Phase/forLine``.
    var newLine: (id: UUID, text: String)?

    init(code: String, mode: ScanSession.Mode, scans: Int = 1) {
        self.code = code
        self.mode = mode
        self.scans = scans
        direction = switch mode {
        case .ask: nil
        case .putIn: .putIn
        case .takeOut: .takeOut
        }
    }

    /// What it is part of, once that is known.
    var parent: ParentRef? {
        switch phase {
        case .lookingUp, .failed, .shopInternal, .deleted: nil
        case .sorted: sortedParent
        case .waiting, .asking, .choosingLot, .counting, .notInStock, .whichLine, .fromReceipt, .forLine: product?.parent
        }
    }

    var isUnknown: Bool { lookup != nil && product == nil }
    var info: ProductInfo? { product?.info ?? lookup?.info }
    /// How many items the scans so far stand for.
    var scannedItems: Int {
        if receiptMark != nil, let receiptCount { return receiptCount }
        if isOneMore { return 1 }
        return leftover ?? scans * (product == nil ? 1 : max(1, lookup?.itemsPerScan ?? 1))
    }

    var storedCount: Int { stored.reduce(0) { $0 + $1.delta } }
    /// The total once everything is sent, so that it does not come and go with each change.
    var expectedTotal: Int? {
        guard let total, failure == nil else { return nil }
        let open = target.count - storedCount
        return max(0, direction == .takeOut ? total - open : total + open)
    }
    var status: Status {
        if let failure { return .failed(failure) }
        return isUpToDate ? .stored : .sending
    }

    var isUpToDate: Bool {
        pending == nil && storedCount == target.count
            && (stored.isEmpty || (storedPlace == target.place && storedWaitingExpiry == target.waitingExpiry))
    }

    /// How many items it stands for in the list.
    var itemCount: Int {
        switch phase {
        case .counting, .sorted, .deleted: target.count
        case .waiting: scannedItems
        default: 0
        }
    }

    /// What can be changed while waiting: scans, or the items left over from a pack.
    var waitingCount: Int { leftover ?? scans }

    /// Can be sent later, with nothing left to decide for now.
    var canWait: Bool { phase == .waiting || (phase == .counting && !wasRefused && !isUpToDate) }
    /// Could not be sent because there is no connection.
    var isHeldBack: Bool { phase == .waiting || (canWait && failure != nil) }

    /// Something the user expects to happen has not happened yet.
    var isUnsent: Bool {
        switch phase {
        case .lookingUp, .waiting, .failed, .asking, .choosingLot, .whichLine: true
        case .counting: !isUpToDate
        case .notInStock, .shopInternal, .sorted, .deleted, .fromReceipt, .forLine: false
        }
    }

    var hasFailed: Bool {
        if case .failed = phase { return true }
        return phase == .counting && failure != nil
    }

    /// Whether it can go without leaving something behind on the server that the list no longer shows.
    var canBeRemoved: Bool {
        switch phase {
        case .lookingUp: false
        case .waiting, .failed, .asking, .choosingLot, .notInStock, .shopInternal, .sorted, .deleted, .whichLine,
             .fromReceipt, .forLine: true
        case .counting: stored.isEmpty && (failure != nil || isUpToDate)
        }
    }

    var canAddMore: Bool {
        guard phase == .counting, failure == nil else { return false }
        guard direction == .takeOut else { return true }
        // Not yet sent changes come off what the server last said.
        return (lot?.count ?? 0) - (target.count - storedCount) > 0
    }

    var canTakeAway: Bool { phase == .counting && failure == nil && target.count > 0 }
    var expiresOn: LocalDate? { target.place?.expiresOn ?? target.waitingExpiry ?? lot?.expiresOn ?? readDate }

    /// Of one of them, in grams.
    var weight: Int? { target.place?.weight ?? lot?.weight ?? sortedWeight }

    /// Whether a date the camera sees next is meant for it.
    var canGetDate: Bool {
        switch phase {
        case .lookingUp, .waiting, .asking: direction != .takeOut && readDate == nil
        case .counting: direction == .putIn && target.count > 0 && expiresOn == nil
        // For the form.
        case .shopInternal: mode != .takeOut && readDate == nil
        default: false
        }
    }

    /// Whether a photo of its package helps to sort it out. Nil while it is not known what it is.
    var needsPhoto: Bool? {
        guard direction != .takeOut, !code.isEmpty, !ScannedCode.isShopInternal(code) else { return false }
        return switch phase {
        case .lookingUp: nil
        case .asking: isUnknown
        case .counting: isUnknown && target.count > 0
        case .waiting: product == nil
        default: false
        }
    }

    /// Whether a shop's label the camera sees next is meant for it. Goes on until weight and date are known.
    var canGetLabel: Bool {
        guard readWeight == nil || readDate == nil else { return false }
        return switch phase {
        case .lookingUp, .waiting, .asking: direction != .takeOut && ScannedCode.isShopInternal(code)
        case .shopInternal: mode != .takeOut
        default: false
        }
    }

    var wantsExpiry: Bool {
        guard direction == .putIn, asksForExpiry else { return false }
        return phase == .counting ? target.count > 0 : phase == .waiting && readDate == nil
    }

    var wantsWeight: Bool {
        phase == .counting && direction == .putIn && canBeWeighed && asksForWeight && target.count > 0
    }

    /// The next thing to send, or nil if the server has what the user wants.
    ///
    /// The last change is undone where that is enough. Otherwise a new event is sent on top, so that all
    /// of them can still be undone in reverse order.
    func nextStep() -> Step? {
        let difference = target.count - storedCount
        guard let product else {
            // An inbox item cannot be changed, so another date means another item.
            if let last = stored.last, difference < 0 || storedWaitingExpiry != target.waitingExpiry {
                return .leaveInbox(last.id)
            }
            guard difference > 0 else { return nil }
            return .enterInbox(InboxCreate(id: UUID(), code: code, scans: 1, expiresOn: target.waitingExpiry))
        }
        if let last = stored.last {
            // All of a receipt line goes back the way it came, so that the server opens the line again.
            if receiptMark != nil, target.count == 0 { return .event(.undo(id: UUID(), eventId: last.id), delta: -last.delta) }
            let moves = storedPlace != target.place
            let undoes = difference.signum() == -last.delta.signum() && abs(last.delta) <= abs(difference)
            if moves || undoes { return .event(.undo(id: UUID(), eventId: last.id), delta: -last.delta) }
        }
        guard difference != 0 else { return nil }
        let isAdding = (difference > 0) == (direction == .putIn)
        let count = abs(difference)
        if isAdding {
            let place = direction == .putIn ? target.place : lot.map { Place($0) }
            guard let place else { return nil }
            return .event(
                .add(
                    id: UUID(), productId: product.id, locationId: place.locationId, expiresOn: place.expiresOn,
                    weight: place.weight, count: count, receipt: stored.isEmpty ? receiptMark : nil),
                delta: difference)
        }
        let lotId = direction == .takeOut ? lot?.id : stored.last?.lotId
        return lotId.map { .event(.use(id: UUID(), lotId: $0, count: count), delta: difference) }
    }
}

extension ScanRow.Place {
    init(_ lot: Lot) { self.init(locationId: lot.locationId, expiresOn: lot.expiresOn, weight: lot.weight) }
}

/// A ``ScanRow`` that is not finished, as kept on the phone.
nonisolated struct SavedScan: Codable, Equatable {
    var code: String
    var mode: ScanSession.Mode
    var direction: ScanRow.Direction?
    var scans: Int
    var leftover: Int?
    var readDate: LocalDate?
    /// Not in what older versions of the app have written, like the next one.
    var readWeight: Int?
    var labelText: [String]?
    var lookup: BarcodeLookup?
    var product: Product?
    var mayHaveBeenSent = false
    /// Nil if it has to be looked up again, and nothing of it was sent.
    var progress: Progress?

    struct Progress: Codable, Equatable {
        var target: ScanRow.Target
        var lot: Lot?
        var asksForExpiry: Bool
        /// Not in what older versions of the app have written.
        var canBeWeighed: Bool?
        var asksForWeight: Bool?
        var stored: [ScanRow.Stored]
        var storedPlace: ScanRow.Place?
        var storedWaitingExpiry: LocalDate?
        var inboxItems: [InboxItem]
        var pending: ScanRow.Step?
        var leavesWhenEmpty: Bool
    }

    /// The part that is read even if the rest cannot be, because another version of the app has written it.
    /// Keep these names, or read the old ones too.
    struct Essentials: Decodable {
        /// Nil if nothing is left to do.
        let scan: SavedScan?

        private enum CodingKeys: String, CodingKey {
            case code, mode, direction, scans, leftover, readDate, readWeight, mayHaveBeenSent, progress
        }

        private struct Counts: Decodable {
            struct Target: Decodable { let count: Int }
            struct Stored: Decodable { let delta: Int }

            let target: Target
            let stored: [Stored]
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            var scan = SavedScan(
                code: try container.decode(String.self, forKey: .code),
                mode: (try? container.decode(ScanSession.Mode.self, forKey: .mode)) ?? .ask,
                direction: try? container.decode(ScanRow.Direction.self, forKey: .direction),
                scans: (try? container.decode(Int.self, forKey: .scans)) ?? 1,
                leftover: try? container.decode(Int.self, forKey: .leftover),
                readDate: try? container.decode(LocalDate.self, forKey: .readDate),
                readWeight: try? container.decode(Int.self, forKey: .readWeight),
                mayHaveBeenSent: (try? container.decode(Bool.self, forKey: .mayHaveBeenSent)) ?? false)
            if container.contains(.progress), (try? container.decodeNil(forKey: .progress)) != true {
                // The last request may have arrived, and its id cannot be relied on. So the user has to decide.
                scan.direction = nil
                scan.mayHaveBeenSent = true
                if let counts = try? container.decode(Counts.self, forKey: .progress) {
                    let open = counts.target.count - counts.stored.reduce(0) { $0 + $1.delta }
                    guard open > 0 else { self.scan = nil; return }
                    scan.leftover = open
                }
            }
            self.scan = scan
        }
    }
}

extension ScanRow {
    var saved: SavedScan {
        let progress = phase != .counting ? nil : SavedScan.Progress(
            target: target, lot: lot, asksForExpiry: asksForExpiry, canBeWeighed: canBeWeighed,
            asksForWeight: asksForWeight, stored: stored, storedPlace: storedPlace,
            storedWaitingExpiry: storedWaitingExpiry, inboxItems: inboxItems, pending: pending,
            leavesWhenEmpty: leavesWhenEmpty)
        return SavedScan(
            code: code, mode: mode, direction: direction, scans: scans, leftover: leftover, readDate: readDate,
            readWeight: readWeight, labelText: labelText, lookup: lookup, product: product, mayHaveBeenSent: mayHaveBeenSent, progress: progress)
    }

    convenience init(_ saved: SavedScan) {
        self.init(code: saved.code, mode: saved.mode, scans: saved.scans)
        direction = saved.direction
        leftover = saved.leftover
        readDate = saved.readDate
        readWeight = saved.readWeight
        labelText = saved.labelText
        lookup = saved.lookup
        product = saved.product
        isNew = false
        mayHaveBeenSent = saved.mayHaveBeenSent
        if mayHaveBeenSent { notice = String(localized: .scanMaybeSent) }
        guard let progress = saved.progress else { return }
        phase = .counting
        needsLookup = false
        target = progress.target
        lot = progress.lot
        asksForExpiry = progress.asksForExpiry
        canBeWeighed = progress.canBeWeighed ?? false
        asksForWeight = progress.asksForWeight ?? false
        stored = progress.stored
        storedPlace = progress.storedPlace
        storedWaitingExpiry = progress.storedWaitingExpiry
        inboxItems = progress.inboxItems
        pending = progress.pending
        leavesWhenEmpty = progress.leavesWhenEmpty
    }
}

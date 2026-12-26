import Foundation
import Observation

/// One line of the scan list. ``ScanSession`` changes it, the views only read it.
@Observable
final class ScanRow: Identifiable {
    nonisolated enum Direction { case putIn, takeOut }

    enum Phase: Equatable {
        case lookingUp
        /// Could not be looked up. Nothing was sent.
        case failed(String)
        /// Put in or take out?
        case asking
        /// Which item, or how much of it?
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

    nonisolated struct Place: Equatable {
        var locationId: UUID
        var expiresOn: LocalDate?
        /// Of one item, in grams.
        var weight: Int?
    }

    /// What the user wants. The server's state follows it step by step.
    nonisolated struct Target: Equatable {
        var count = 0
        /// Only for known products being put in.
        var place: Place?
        /// Only for unknown products, which have no place yet.
        var waitingExpiry: LocalDate?
    }

    /// An event, or an inbox item, that the server has and that has not been undone.
    nonisolated struct Stored: Equatable {
        let id: UUID
        /// Change to the row's count, so taking out is positive in a "take out" row.
        let delta: Int
        var lotId: UUID?
    }

    nonisolated enum Step: Equatable {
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

    var product: Product?
    var target = Target()
    /// The one being taken from.
    var lot: Lot?
    /// Only this much of one item is taken out. The count is then 1, or 0 once that was put back.
    var part: Part?
    /// What was in the item after that, as of the last answer.
    var partLeft: Part?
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
        case .asking, .choosingLot, .counting, .notInStock, .whichLine, .fromReceipt, .forLine: product?.parent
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
        if part != nil { return total }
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
        default: 0
        }
    }

    /// Something the user expects to happen has not happened yet.
    var isUnsent: Bool {
        switch phase {
        case .lookingUp, .failed, .asking, .choosingLot, .whichLine: true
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
        case .failed, .asking, .choosingLot, .notInStock, .shopInternal, .sorted, .deleted, .whichLine,
             .fromReceipt, .forLine: true
        case .counting: stored.isEmpty && (failure != nil || isUpToDate)
        }
    }

    var canAddMore: Bool {
        guard phase == .counting, failure == nil, part == nil else { return false }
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
        case .lookingUp, .asking: direction != .takeOut && readDate == nil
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
        default: false
        }
    }

    /// Whether a shop's label the camera sees next is meant for it. Goes on until weight and date are known.
    var canGetLabel: Bool {
        guard readWeight == nil || readDate == nil else { return false }
        return switch phase {
        case .lookingUp, .asking: direction != .takeOut && ScannedCode.isShopInternal(code)
        case .shopInternal: mode != .takeOut
        default: false
        }
    }

    var wantsExpiry: Bool {
        phase == .counting && direction == .putIn && asksForExpiry && target.count > 0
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
                    weight: place.weight, left: direction == .takeOut ? lot?.left : nil, count: count, receipt: stored.isEmpty ? receiptMark : nil),
                delta: difference)
        }
        let lotId = direction == .takeOut ? lot?.id : stored.last?.lotId
        return lotId.map { .event(.use(id: UUID(), lotId: $0, count: count, amount: part), delta: difference) }
    }
}

extension ScanRow.Place {
    init(_ lot: Lot) { self.init(locationId: lot.locationId, expiresOn: lot.expiresOn, weight: lot.weight) }
}

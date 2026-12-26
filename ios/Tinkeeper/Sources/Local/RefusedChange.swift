import Foundation

/// A change made on this phone that the server refused later, because of what others had changed meanwhile. Nothing of
/// it was done.
nonisolated struct RefusedChange: Codable, Equatable, Identifiable {
    let command: Command
    let refusal: SyncAnswer.Refusal
    /// Of the product or parent product, as it was called when this was made. Nil if it has none.
    var name: String?
    /// The one it was to be merged into
    var otherName: String?
    var locationName: String?
    /// It was deleted meanwhile. Nil in changes that an older version has stored.
    var isLocationGone: Bool?
    /// For choosing another item
    var parentId: UUID?
    /// Of the product, for sorting it out again
    var barcodes: [Barcode] = []

    var id: UUID { command.id }

    /// To take out or discard. Nil if it was something else, or if choosing another item does not help.
    var removal: (kind: Removal, count: Int, amount: Part?)? {
        guard refusal.code == "not_enough_stock", let count = command.content.count else { return nil }
        return switch command.content.type {
        case .use: (.takeOut, count, command.content.amount)
        case .discard: (.discard, count, command.content.amount)
        default: nil
        }
    }

    /// For something put in whose product was deleted meanwhile. Nil if it cannot be scanned either.
    var inboxItem: InboxCreate? {
        let content = command.content
        guard refusal.code == "not_found", content.type == .add || content.type == .resolveInbox else { return nil }
        let count = content.count ?? 1
        // Without one that fits, the number is asked again when it is sorted out.
        guard let barcode = barcodes.first(where: { count.isMultiple(of: $0.itemsPerScan) }) ?? barcodes.first else {
            return nil
        }
        return InboxCreate(
            id: UUID(), code: barcode.code, scans: max(1, count / barcode.itemsPerScan), expiresOn: content.expiresOn)
    }

    /// Without those that were taken from another item meanwhile. Nil if none are left.
    func without(_ taken: Int) -> Self? {
        guard let count = command.content.count, count > taken else { return nil }
        var content = command.content
        content.count = count - taken
        let rest = Command(id: command.id, madeAt: command.madeAt, seen: command.seen, content: content)
        return Self(
            command: rest, refusal: refusal, name: name, otherName: otherName, locationName: locationName,
            isLocationGone: isLocationGone, parentId: parentId, barcodes: barcodes)
    }
}

nonisolated extension RefusedChange {
    /// What was tried: "Take out 2 Cirio Chopped tomatoes"
    var title: LocalizedStringResource {
        let content = command.content
        let count = content.count ?? 1
        let name = name ?? String(localized: .refusedNameless)
        return switch content.type {
        case .add, .resolveInbox: .refusedAdd(count: count, product: name)
        case .use where content.amount != nil:
            .refusedUsePart(amount: content.amount.map(StockText.part) ?? "", product: name)
        case .discard where content.amount != nil:
            .refusedDiscardPart(amount: content.amount.map(StockText.part) ?? "", product: name)
        case .setLeft: .refusedLeft(count: count, product: name)
        case .use: .refusedUse(count: count, product: name)
        case .discard: .refusedDiscard(count: count, product: name)
        case .move:
            locationName.map { .refusedMove(count: count, product: name, location: $0) } ?? .refusedEdit(name: name)
        case .setExpiry: .refusedDate(count: count, product: name)
        case .setWeight: .refusedWeight(count: count, product: name)
        case .correct: .refusedCorrect(product: name, change: StockText.signed(content.delta ?? 0))
        case .undo: .refusedUndo(product: name)
        case .addToInbox, .discardInbox: .refusedInbox(product: name)
        case .createLocation, .createParent, .createProduct: .refusedCreate(name: name)
        case .renameLocation: locationName.map { .refusedRename(old: $0, new: name) } ?? .refusedEdit(name: name)
        case .editParent, .editProduct: .refusedEdit(name: name)
        case .setBarcode: .refusedBarcode(product: name)
        case .deleteLocation: .refusedDelete(name: locationName ?? name)
        case .deleteParent, .deleteProduct: .refusedDelete(name: name)
        case .mergeParent: otherName.map { .refusedMerge(name: name, into: $0) } ?? .refusedEdit(name: name)
        }
    }

    /// Why not
    var reason: String {
        if isLocationGone == true { return String(localized: .refusedLocationGone) }
        return APIError.rejected(code: refusal.code, message: refusal.message).localizedDescription
    }
}

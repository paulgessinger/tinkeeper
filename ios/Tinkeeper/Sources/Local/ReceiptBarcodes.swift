import Foundation

/// Barcodes that are new for the household, scanned for the lines of a receipt that is not finished, see "Scan the
/// packages" in `docs/design.md`. The server does not have them before the line is put in, so they are kept here,
/// to be found again when the receipt is opened again. Only for a while: a receipt that is put in drops them.
struct ReceiptBarcodes {
    var defaults = UserDefaults.standard

    func load(_ receiptId: UUID) -> [UUID: FoundProduct] {
        guard let data = defaults.data(forKey: key(receiptId)) else { return [:] }
        return (try? JSONDecoder.tinkeeper.decode([UUID: FoundProduct].self, from: data)) ?? [:]
    }

    func save(_ found: [UUID: FoundProduct], for receiptId: UUID) {
        guard !found.isEmpty, let data = try? JSONEncoder.tinkeeper.encode(found) else {
            return defaults.removeObject(forKey: key(receiptId))
        }
        defaults.set(data, forKey: key(receiptId))
    }

    /// Of all receipts, also of those that somebody else has finished.
    func removeAll() {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(Self.prefix) {
            defaults.removeObject(forKey: key)
        }
    }

    private static let prefix = "receiptBarcodes."

    private func key(_ receiptId: UUID) -> String { Self.prefix + receiptId.uuidString }
}

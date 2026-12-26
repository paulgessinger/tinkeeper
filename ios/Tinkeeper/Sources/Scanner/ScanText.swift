import Foundation

/// Wording shared by the scan list, sorting and VoiceOver.
enum ScanText {
    /// "Mutti Peeled tomatoes, 400 g"
    static func title(_ info: ProductInfo?, fallback: String) -> String {
        let name = info?.name ?? fallback
        let brand = info?.brand.flatMap { name.localizedCaseInsensitiveContains($0) ? nil : $0 }
        return [[brand, name].compactMap(\.self).joined(separator: " "), info?.size.map(StockText.size)]
            .compactMap(\.self).joined(separator: ", ")
    }

    static func title(of row: ScanRow) -> String {
        title(row.info, fallback: row.product?.displayName ?? barcode(row.code))
    }

    /// What one of its items weighs.
    static func weight(of row: ScanRow) -> String? {
        row.weight.map { StockText.weight($0, count: row.target.count) }
    }

    /// "Taken out 2 pieces" and "4 pieces left". Empty for whole items.
    static func part(of row: ScanRow) -> [String] {
        guard let part = row.part else { return [] }
        return [String(localized: .scanTakenPart(amount: StockText.part(part))), row.partLeft.map { StockText.left($0) }]
            .compactMap(\.self)
    }

    /// Weight and date read before it was put in.
    static func read(for row: ScanRow) -> [String] {
        [row.readWeight.map { StockText.weight($0) }, row.readDate.map(date)].compactMap(\.self)
    }

    /// "4 000000 002741", as printed.
    static func barcode(_ code: String) -> String {
        guard code.count == 13 else { return code }
        return "\(code.prefix(1)) \(code.dropFirst().prefix(6)) \(code.suffix(6))"
    }

    static func outcome(of row: ScanRow) -> String {
        let count = row.target.count
        if row.part != nil, count > 0 { return ([title(of: row)] + part(of: row)).joined(separator: ", ") }
        if row.isUnknown { return String(localized: .scanAnnounceNew(product: title(of: row), count: count)) }
        let done = row.direction == .putIn
            ? LocalizedStringResource.scanAnnouncePutIn(count: count) : .scanAnnounceTakenOut(count: count)
        let total = row.total.map {
            LocalizedStringResource.scanAnnounceTotal(count: $0, parent: row.product?.parent.name ?? "")
        }
        return [title(of: row), String(localized: done), weight(of: row), total.map { String(localized: $0) }]
            .compactMap(\.self).joined(separator: ", ")
    }

    nonisolated static func date(_ date: LocalDate) -> String {
        date.date.formatted(.dateTime.day().month(.abbreviated).year())
    }
}

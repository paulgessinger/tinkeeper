import Foundation

/// Wording shared by the scan list, sorting and VoiceOver.
enum ScanText {
    /// "Mutti Peeled tomatoes, 400 g"
    static func title(_ info: ProductInfo?, fallback: String) -> String {
        let name = info?.name ?? fallback
        let brand = info?.brand.flatMap { name.localizedCaseInsensitiveContains($0) ? nil : $0 }
        return [[brand, name].compactMap(\.self).joined(separator: " "), info?.size.map(size)]
            .compactMap(\.self).joined(separator: ", ")
    }

    static func title(of row: ScanRow) -> String {
        title(row.info, fallback: row.product?.displayName ?? barcode(row.code))
    }

    static func size(_ size: Size) -> String {
        let isLarge = size.value >= 1000
        let unit = switch size.unit {
        case .gram: isLarge ? "kg" : "g"
        case .millilitre: isLarge ? "l" : "ml"
        }
        let value = isLarge ? size.value / 1000 : size.value
        return "\(value.formatted(.number.precision(.fractionLength(0...3)).grouping(.never))) \(unit)"
    }

    /// "4 000000 002741", as printed.
    static func barcode(_ code: String) -> String {
        guard code.count == 13 else { return code }
        return "\(code.prefix(1)) \(code.dropFirst().prefix(6)) \(code.suffix(6))"
    }

    static func outcome(of row: ScanRow) -> String {
        if row.isUnknown {
            return "\(title(of: row)) is new, \(row.target.count) waiting to be sorted out"
        }
        let done = row.direction == .putIn ? "put in" : "taken out"
        let total = row.total.map { ", now \($0) \(row.product?.parent.name ?? "")" } ?? ""
        return "\(title(of: row)), \(row.target.count) \(done)\(total)"
    }

    nonisolated static func date(_ date: LocalDate) -> String {
        date.date.formatted(.dateTime.day().month(.abbreviated).year())
    }

    static func name(of shape: PackageShape?) -> String {
        switch shape {
        case nil: "Not set"
        case .babyjar: "Baby jar"
        case .oiltin: "Oil tin"
        case .juicebox: "Juice box"
        case let shape?: shape.rawValue.capitalized
        }
    }
}

import CoreImage
import Foundation
import Vision

/// A line of text on a package, and how large it is printed.
nonisolated struct PrintedLine: Codable, Hashable, Sendable {
    var text: String
    /// Of the text itself, as a part of the longer side of the picture.
    var height: Double
    /// Top and left edge, as parts of the picture, from the top left.
    var top: Double
    var left: Double

    init(text: String, height: Double, top: Double, left: Double) {
        self.text = text
        self.height = height
        self.top = top
        self.left = left
    }

    init?(_ found: RecognizedTextObservation, in size: CGSize) {
        guard let best = found.topCandidates(1).first, size.width > 0, size.height > 0 else { return nil }
        // Along its own edge, as text on packages is often tilted.
        let edge = hypot(
            (found.topLeft.x - found.bottomLeft.x) * size.width, (found.topLeft.y - found.bottomLeft.y) * size.height)
        self.init(
            text: best.string, height: Double(edge / max(size.width, size.height)),
            top: Double(1 - max(found.topLeft.y, found.topRight.y)), left: Double(min(found.topLeft.x, found.bottomLeft.x)))
    }

    static func read(_ image: CIImage) async -> [PrintedLine] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["de-DE", "fr-FR", "it-IT", "en-US"].map { Locale.Language(identifier: $0) }
        guard let found = try? await request.perform(on: image) else { return [] }
        return found.compactMap { PrintedLine($0, in: image.extent.size) }.sorted { $0.top < $1.top }
    }
}

/// What the front of a package says. All of it are suggestions, see `tools/label-reading` for how often they are right.
nonisolated enum PackageFront {
    // MARK: Which side

    /// A ``likeness(_:)`` from here on is taken for the front.
    static let threshold = 0.4

    /// How much a picture looks like the front: few words in large print. Below zero it is likely another side.
    static func likeness(_ lines: [PrintedLine]) -> Double {
        let lines = lines.filter { $0.text.count(where: \.isLetter) >= 3 }
        guard let largest = lines.map(\.height).max() else { return -1 }
        let letters = lines.reduce(0) { $0 + $1.text.count(where: \.isLetter) }
        let small = lines.reduce(0) { $0 + ($1.height < 0.35 * largest ? $1.text.count(where: \.isLetter) : 0) }
        let printed = plain(lines.map(\.text).joined()).filter { $0 != " " }
        let isBack = backWords.count { printed.contains($0) }
        return min(largest / 0.06, 1.5) - Double(letters) / 400 - Double(small) / 400 - 0.5 * Double(isBack)
    }

    /// Only what does not appear on the front. Without spaces, which are not always recognised.
    private static let backWords = [
        "zutaten", "ingredient", "ingredienti", "nahrwert", "nutritionnelle", "nutrizional", "nutritionfacts",
        "brennwert", "energie", "davon", "gesattigte", "acidesgras", "mindestenshaltbar", "aconsommer", "hergestellt",
        "aufbewahr", "conserver", "kohlenhydrate", "glucides", "carboidrati",
    ]

    // MARK: Size

    struct Amount: Equatable, Codable {
        /// In grams, millilitres or pieces.
        var value: Double
        var unit: String
    }

    private static let several = Pattern(
        #"(?<![\d.,])(\d{1,2})\s?[X×]\s?(\d{1,4}(?:[.,]\d{1,3})?)\s?(KG|G|GR|ML|CL|DL|L|LITER|LITRES?|LITRI)(?![A-Z\d])"#)
    private static let single = Pattern(
        #"(?<![\d.,])(\d{1,4}(?:[.,]\d{1,3})?)\s?(KG|G|GR|ML|CL|DL|L|LITER|LITRES?|LITRI)(?![A-Z\d])(?!\s?/|\s?(?:PRO|PER|PAR)\b)"#)

    /// Nothing else in the line, except for what belongs to a net weight.
    private static let alone = Pattern(
        #"^\W*(?:NETTO|NET|POIDS|PESO|INHALT|GEWICHT|FÜLLGEWICHT|MENGE|WT|\W|[E℮])*(?:\d{1,2}\s?[X×]\s?)?\d[\d.,]*\s?[A-Z]{1,6}\s?[E℮]?\W*$"#)
    private static let estimated = Pattern(#"\d\s?(?:KG|G|ML|CL|L)\s?[E℮](?![A-Z])"#)

    /// The net amount. Nil if there is only what can be a serving, or a line of the nutrition table.
    static func size(in lines: [PrintedLine]) -> Amount? {
        var found: [(amount: Amount, score: Int, height: Double)] = []
        for (index, line) in lines.enumerated() {
            var text = line.text.uppercased()
            let around = plain(text)
            let before = index > 0 ? plain(lines[index - 1].text).filter { $0 != " " } : ""
            var score = 0
            if alone.matches(text) { score += 2 }
            if estimated.matches(text) { score += 2 }
            if netWords.contains(where: around.contains) { score += 2 }
            if ["netto", "poidsnet"].contains(where: before.contains) { score += 1 }
            if otherWords.contains(where: around.contains) || text.contains("(") || text.contains("*") { score -= 3 }
            func add(_ value: Double?, _ unit: String, times: Double = 1) {
                guard let value, let amount = amount(value * times, unit), amount.value >= 20, amount.value <= 20_000 else { return }
                // The nutrition table is about 100 g.
                found.append((amount, score + (times > 1 ? 2 : 0) - (amount.value == 100 ? 1 : 0), line.height))
            }
            several.take(from: &text) { parts, _ in
                add(number(parts[2]), parts[3] ?? "", times: number(parts[1]) ?? 1)
            }
            single.take(from: &text) { parts, _ in add(number(parts[1]), parts[2] ?? "") }
        }
        return found.filter { $0.score >= 1 }.max { ($0.score, $0.height) < ($1.score, $1.height) }?.amount
    }

    private static let netWords = ["netto", "poids", "peso", "gewicht", "inhalt", "fullmenge"]
    /// Per serving, or of one nutrient.
    private static let otherWords = [
        "protein", "eiwei", "zucker", "sucre", "fett", "fat", "portion", "porzion", "serving", "kcal", "kj", "enthal",
        "contain", "contient", "pro 100", "pour 100", "per 100", "je 100", "fur 100", " in ", "essloffel", "tasse",
    ]

    private static func number(_ text: String?) -> Double? {
        text.flatMap { Double($0.replacingOccurrences(of: ",", with: ".")) }
    }

    private static func amount(_ value: Double, _ unit: String) -> Amount? {
        switch unit {
        case "KG": Amount(value: value * 1000, unit: "g")
        case "G", "GR": Amount(value: value, unit: "g")
        case "ML": Amount(value: value, unit: "ml")
        case "CL": Amount(value: value * 10, unit: "ml")
        case "DL": Amount(value: value * 100, unit: "ml")
        case "L", "LITER", "LITRE", "LITRES", "LITRI": Amount(value: value * 1000, unit: "ml")
        default: nil
        }
    }

    // MARK: Brand

    /// The largest line that has one of these brands as whole words.
    static func brand(in lines: [PrintedLine], known: [String]) -> String? {
        let texts = lines.map { (" " + words($0.text) + " ", $0.height) }
        return known.compactMap { brand -> (String, Double)? in
            let wanted = words(brand)
            guard wanted.count >= 3,
                  let height = texts.filter({ $0.0.contains(" " + wanted + " ") }).map(\.1).max() else { return nil }
            // "Ja! Natürlich" rather than "Ja!".
            return (brand, height * (1 + Double(wanted.count) / 100))
        }.max { $0.1 < $1.1 }?.0
    }

    static func words(_ text: String) -> String {
        plain(text).split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    static func plain(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .widthInsensitive, .caseInsensitive], locale: nil).lowercased()
    }
}

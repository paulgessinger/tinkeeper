import CoreImage
import Foundation
import FoundationModels

/// Asks the language model of the phone for the name and the brand on the front of a package.
nonisolated enum PackageText {
    @Generable
    struct Answer: Codable {
        @Guide(description: "The brand as printed, for example Barilla, Migros Bio or REWE Beste Wahl. Leave out if there is none.")
        var brand: String?
        @Guide(description: "What the food is called, as printed, without the brand and without the amount, for example Speisekartoffeln festkochend or Penne Rigate. In one language. Not a slogan, a seal, a claim or a serving suggestion.")
        var name: String?
    }

    static let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 200)
    static let instructions = Instructions("""
        You read the front of food packages from Germany, Switzerland and France. Copy the fields exactly as they are \
        printed. Leave out a field that is not printed. Never translate or guess.
        """)

    /// The model looks at the picture, which works much better than the recognised text alone. It misspells and makes
    /// things up, so the text then has the last word.
    static func suggest(from image: CIImage, lines: [PrintedLine], brands: [String]) async -> (name: String?, brand: String?) {
        let known = PackageFront.brand(in: lines, known: brands)
        guard !lines.isEmpty, SystemLanguageModel.default.isAvailable, let answer = try? await answer(for: image) else {
            return (nil, known)
        }
        return corrected(answer, by: lines, brands: brands)
    }

    static func corrected(
        _ answer: Answer, by lines: [PrintedLine], brands: [String]
    ) -> (name: String?, brand: String?) {
        let brand = answer.brand.flatMap { checked($0, in: lines) }
        let known = brand.flatMap { brand in
            brands.first { isSimilar(PackageFront.words($0), PackageFront.words(brand)) }
        } ?? (brand == nil ? PackageFront.brand(in: lines, known: brands) : nil)
        var name = answer.name.flatMap { checked($0, in: lines) }
        if let given = name, PackageFront.words(given) == PackageFront.words(known ?? brand ?? "") { name = nil }
        return (name, known ?? brand)
    }

    /// With the spelling on the package. Not dropped if the text recognition has not found it, which misses more than
    /// the model makes up. Only the examples it was given are.
    static func checked(_ text: String, in lines: [PrintedLine]) -> String? {
        let printed = lines.flatMap { $0.text.split { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" }.map(String.init) }
        let together = lines.map { PackageFront.words($0.text).filter { $0 != " " } }.joined()
        let wanted = PackageFront.words(text).filter { $0 != " " }
        let isExample = examples.contains(wanted) && !together.contains(wanted)
        guard !isExample else { return nil }
        let words = text.split(whereSeparator: \.isWhitespace).prefix(12).map { word -> String in
            let plain = PackageFront.words(String(word)).filter { $0 != " " }
            guard plain.count >= 5, !together.contains(plain),
                  let same = printed.first(where: { $0.count >= word.count && isSimilar(PackageFront.words($0), plain) })
            else { return String(word) }
            return same
        }
        let result = words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: ",;:-–*®™")))
        guard result.count >= 2, result.count <= 80, result.contains(where: \.isLetter) else { return nil }
        // Packages are often in capitals.
        guard !result.contains(where: \.isLowercase), result.count > 4 else { return result }
        return result.prefix(1) + result.dropFirst().lowercased()
    }

/// Those of ``Answer``, without spaces.
    private static let examples: Set = [
        "speisekartoffelnfestkochend", "speisekartoffeln", "pennerigate", "barilla", "migrosbio", "rewebestewahl",
    ]

    /// One wrong letter in five. With one in four, right brands were changed to misread ones.
    static func isSimilar(_ one: String, _ other: String) -> Bool {
        let a = Array(one), b = Array(other), allowed = min(a.count, b.count) / 5
        guard abs(a.count - b.count) <= allowed else { return false }
        var row = Array(0...b.count)
        for i in a.indices {
            var last = row[0]
            row[0] = i + 1
            for j in b.indices {
                let changed = last + (a[i] == b[j] ? 0 : 1)
                last = row[j + 1]
                row[j + 1] = min(changed, row[j] + 1, last + 1)
            }
        }
        return row[b.count] <= allowed
    }

    static func answer(for image: CIImage) async throws -> Answer {
        try await LanguageModelSession(instructions: instructions).respond(
            generating: Answer.self, options: options) {
            Prompt("Read the front of the package in this picture.")
            Attachment(image)
        }.content
    }
}

import Foundation
import FoundationModels

/// Finds the name of the food on a shop's label, with the language model of the phone.
///
/// It is only right three times out of four, so it is a suggestion that nothing is done with until it is tapped.
/// Without Apple Intelligence there is none.
nonisolated enum LabelName {
    /// Only the name is used. Asked for the name alone, the model takes other lines for it more often.
    @Generable
    struct Answer: Codable {
        @Guide(description: "The name the shop gives this food, as printed, in one language, for example Le Gruyère, Poulet Minifilet or Bio Bananen. It mostly stands at the top. Not the shop, a brand alone, a slogan, an ingredient or the legal description below the name.")
        var name: String?
        @Guide(description: "Net weight of this package as printed with its unit, for example 0,345 kg or 212 g. Never a nutrition fact.")
        var weight: String?
        @Guide(description: "Price per kilogram as printed, for example 12,90")
        var pricePerKilo: String?
        @Guide(description: "Total price to pay for this package as printed, for example 4,51")
        var price: String?
        @Guide(description: "Use-by or best-before date as printed, not the packing or sell-by date")
        var expiry: String?
    }

    /// It sometimes repeats itself without end.
    static let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 300)
    static let instructions = Instructions("""
        You read price labels that shops print for weighed food such as cheese, meat and fruit. They are in German, \
        French, Italian or other languages. Copy the fields exactly as they are printed. Leave out a field that is \
        not printed. Never calculate or guess a value.
        """)

    /// Loads the model, which can take several seconds the first time.
    static func prepare() {
        if SystemLanguageModel.default.isAvailable { LanguageModelSession(instructions: instructions).prewarm() }
    }

    /// `text` are the lines as recognised.
    static func suggest(from text: [String]) async -> String? {
        guard !text.isEmpty, SystemLanguageModel.default.isAvailable else { return nil }
        return try? await answer(for: text).name.flatMap { checked($0, in: text) }
    }

    static func answer(for text: [String]) async throws -> Answer {
        let lines = text.joined(separator: "\n")
        let session = LanguageModelSession(instructions: instructions)
        return try await session.respond(
            to: Prompt("The lines of the label, as the text recognition found them, with possible misreadings:\n\n\(lines)"),
            generating: Answer.self, options: options).content
    }

    /// Nil if it is not on the label, as the model also makes up names.
    static func checked(_ name: String, in text: [String]) -> String? {
        let name = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard name.count >= 3, name.count <= 80, name.contains(where: \.isLetter),
              plain(text.joined()).contains(plain(name)) else { return nil }
        // Labels are often in capitals.
        guard !name.contains(where: \.isLowercase) else { return name }
        return name.prefix(1) + name.dropFirst().lowercased()
    }

    private static func plain(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .widthInsensitive, .caseInsensitive], locale: nil)
            .filter { !$0.isWhitespace }
    }
}

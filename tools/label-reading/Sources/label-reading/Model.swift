import CoreImage
import Foundation
import FoundationModels

/// Apple's on-device language model, as an alternative to `Rules`.
@Generable
struct ModelAnswer: Codable {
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

enum Model {
    /// It sometimes repeats itself without end.
    static let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 300)
    static let instructions = """
        You read price labels that shops print for weighed food such as cheese, meat and fruit. They are in German, \
        French, Italian or other languages. Copy the fields exactly as they are printed. Leave out a field that is \
        not printed. Never calculate or guess a value.
        """

    static func read(_ page: Page) async throws -> ModelAnswer {
        let text = page.lines.map(\.text).joined(separator: "\n")
        let session = LanguageModelSession(instructions: instructions)
        return try await session.respond(
            to: "The lines of the label, as the text recognition found them, with possible misreadings:\n\n" + text,
            generating: ModelAnswer.self, options: options).content
    }

    static func look(at url: URL) async throws -> ModelAnswer {
        let session = LanguageModelSession(instructions: instructions)
        return try await session.respond(
            generating: ModelAnswer.self, options: options
        ) {
            "Read the label in this picture."
            Attachment(imageURL: url)
        }.content
    }
}

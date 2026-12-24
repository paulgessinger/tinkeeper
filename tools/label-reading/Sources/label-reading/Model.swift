import CoreImage
import Foundation
import FoundationModels

/// Apple's on-device language model, as an alternative to the rules.
enum Model {
    static func read(_ page: Page) async throws -> LabelName.Answer {
        try await LabelName.answer(for: page.lines.map(\.text))
    }

    static func look(at url: URL) async throws -> LabelName.Answer {
        let session = LanguageModelSession(instructions: LabelName.instructions)
        return try await session.respond(
            generating: LabelName.Answer.self, options: LabelName.options
        ) {
            "Read the label in this picture."
            Attachment(imageURL: url)
        }.content
    }
}

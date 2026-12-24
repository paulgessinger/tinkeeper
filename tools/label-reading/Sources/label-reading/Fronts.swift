import CoreImage
import Foundation
import FoundationModels

/// Tries to read name, brand and size from pictures of packages.
enum Fronts {
    struct Sheet: Codable {
        var picture: String
        var lines: [PrintedLine]
    }

    /// As the camera of the app would see it, whose pictures are 1080 pixels wide.
    static func image(_ url: URL) -> CIImage? {
        guard let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { return nil }
        let scale = min(1, 1440 / max(image.extent.width, image.extent.height))
        let small = image.transformed(by: .init(scaleX: scale, y: scale))
        return small.transformed(by: .init(translationX: -small.extent.minX, y: -small.extent.minY))
    }

    static func read(_ url: URL) async -> Sheet? {
        guard let image = image(url) else { return nil }
        return Sheet(picture: url.deletingPathExtension().lastPathComponent, lines: await PrintedLine.read(image))
    }

    /// The model looks at the picture itself, with or without the recognised text.
    static func look(at url: URL, lines: [PrintedLine]?) async throws -> PackageText.Answer {
        let session = LanguageModelSession(instructions: PackageText.instructions)
        return try await session.respond(generating: PackageText.Answer.self, options: PackageText.options) {
            lines.map(PackageText.prompt) ?? Prompt("Read the front of the package in this picture.")
            Attachment(imageURL: url)
        }.content
    }
}

extension PackageText {
    static func answer(for lines: [PrintedLine]) async throws -> Answer {
        try await LanguageModelSession(instructions: instructions).respond(
            to: prompt(lines), generating: Answer.self, options: options).content
    }

    /// Only for comparison. The larger, the more likely it is the name or the brand.
    static func prompt(_ lines: [PrintedLine]) -> Prompt {
        let largest = lines.map(\.height).max() ?? 1
        let listed = lines.sorted { $0.height > $1.height }.prefix(40).sorted { $0.top < $1.top }
            .map { "[\(Int(($0.height / largest * 100).rounded()))] \($0.text)" }.joined(separator: "\n")
        return Prompt("""
            The lines on the package from top to bottom, as the text recognition found them, with possible misreadings. \
            The number in front says how large the line is printed, 100 being the largest:

            \(listed)
            """)
    }
}

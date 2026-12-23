import CoreImage
import Foundation
import Vision

/// What Vision finds in one picture. Coordinates are in pixels, with y pointing down.
struct Page: Codable {
    struct Line: Codable {
        var text: String
        var confidence: Float
        /// Top left, top right, bottom right and bottom left, as seen by someone reading the line.
        var corners: [[Double]]
    }

    var picture: String
    var width: Double
    var height: Double
    /// Degrees by which the picture was turned before reading it.
    var turned: Int
    var lines: [Line]
    var barcodes: [String]
}

enum Reader {
    static let languages = ["de-DE", "fr-FR", "it-IT", "en-US"]

    static func read(_ url: URL, languages: [String], turn: Int) async throws -> Page {
        guard var image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let orientations: [Int: CGImagePropertyOrientation] = [90: .right, 180: .down, 270: .left]
        if let orientation = orientations[turn] { image = image.oriented(orientation) }
        let size = image.extent.size

        var text = RecognizeTextRequest()
        text.recognitionLevel = .accurate
        text.usesLanguageCorrection = false
        text.recognitionLanguages = languages.map { Locale.Language(identifier: $0) }
        var codes = DetectBarcodesRequest()
        codes.symbologies = [.ean13, .ean8, .upce, .code128, .gs1DataBar, .gs1DataBarExpanded]
        let (found, barcodes) = try await (text.perform(on: image), codes.perform(on: image))

        func point(_ point: NormalizedPoint) -> [Double] {
            [Double(point.x) * size.width, (1 - Double(point.y)) * size.height]
        }
        return Page(
            picture: url.deletingPathExtension().lastPathComponent,
            width: size.width, height: size.height, turned: turn,
            lines: found.compactMap { line in
                guard let best = line.topCandidates(1).first else { return nil }
                return .init(
                    text: best.string, confidence: best.confidence,
                    corners: [line.topLeft, line.topRight, line.bottomRight, line.bottomLeft].map(point))
            },
            barcodes: barcodes.compactMap(\.payloadString))
    }
}

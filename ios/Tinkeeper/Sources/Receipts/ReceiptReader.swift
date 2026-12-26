import CoreImage
import Vision

/// Reads a photo of a receipt on the phone. Only the text leaves it, see `Receipt`.
nonisolated enum ReceiptReader {
    static func read(_ image: CIImage) async -> Receipt? {
        let receipt = ReceiptParser.parse(await rows(in: image))
        return receipt.lines.isEmpty ? nil : receipt
    }

    /// Upright: photos are stored as the sensor saw them, and only say how to turn them.
    static func image(from data: Data) -> CIImage? {
        CIImage(data: data, options: [.applyOrientationProperty: true])
    }

    static func rows(in image: CIImage) async -> [String] {
        var request = RecognizeDocumentsRequest()
        // It would turn abbreviations and prices into words.
        request.textRecognitionOptions.useLanguageCorrection = false
        request.textRecognitionOptions.recognitionLanguages =
            ["de-DE", "fr-FR", "it-IT", "en-US"].map { Locale.Language(identifier: $0) }
        guard let document = try? await request.perform(on: image).first?.document else { return [] }
        return rows(of: document.text.lines.compactMap { PrintedLine($0, in: image.extent.size) })
    }

    /// Text recognition can give the name and the price of a line as two pieces. Those that stand
    /// at the same height are put together again, from left to right.
    static func rows(of pieces: [PrintedLine]) -> [String] {
        var rows: [[PrintedLine]] = []
        for piece in pieces.sorted(by: { $0.top < $1.top }) {
            let middle = piece.top + piece.height / 2
            if let last = rows.indices.last, let first = rows[last].first,
               abs(first.top + first.height / 2 - middle) < min(first.height, piece.height) / 2 {
                rows[last].append(piece)
            } else {
                rows.append([piece])
            }
        }
        return rows.map { $0.sorted { $0.left < $1.left }.map(\.text).joined(separator: " ") }
    }
}

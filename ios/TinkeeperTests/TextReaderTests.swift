import CoreImage
import Testing
import UIKit
@testable import Tinkeeper

@Suite struct TextReaderTests {
    /// The camera delivers its pictures lying on the side, and only the upper part is visible.
    @Test func readsTheVisiblePartUpright() async throws {
        let size = CGSize(width: 1080, height: 1920)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let drawn = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let font: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 60), .foregroundColor: UIColor.black]
            ("Mindestens haltbar bis:" as NSString).draw(at: CGPoint(x: 100, y: 250), withAttributes: font)
            ("12.03.2027" as NSString).draw(at: CGPoint(x: 100, y: 400), withAttributes: font)
            ("31.01.2028" as NSString).draw(at: CGPoint(x: 100, y: 1500), withAttributes: font)
        }
        let picture = CIImage(cgImage: try #require(drawn.cgImage)).oriented(.left)
        #expect(picture.extent.size == CGSize(width: 1920, height: 1080))
        let sensor = picture.transformed(by: .init(translationX: -picture.extent.minX, y: -picture.extent.minY))
        // Upright top is the sensor's left.
        let visible = TextReader.visiblePart(of: sensor, area: CGRect(x: 0, y: 0, width: 0.5, height: 1))
        let lines = await TextReader.lines(in: visible)
        #expect(lines == ["Mindestens haltbar bis:", "12.03.2027"])
        #expect(PrintedDate.find(in: lines, today: try #require(LocalDate("2026-12-22")))?.description == "2027-03-12")
    }
}

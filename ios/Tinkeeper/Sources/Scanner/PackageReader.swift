import CoreImage
import Foundation

extension PackageText {
    /// What the photo of a package says about it. Nil if nothing was found.
    @concurrent nonisolated static func read(_ photo: PackagePhoto, brands: [String]) async -> ProductInfo? {
        guard let image = CIImage(data: photo.jpeg) else { return nil }
        let lines = await PrintedLine.read(image)
        let found = await suggest(from: image, lines: lines, brands: brands)
        var info = ProductInfo(name: found.name, brand: found.brand)
        info.size = PackageFront.size(in: lines).map { Size(value: $0.value, unit: $0.unit == "g" ? .gram : .millilitre) }
        return info == ProductInfo() ? nil : info
    }
}

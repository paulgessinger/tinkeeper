import SwiftUI

/// What a package looks like. Its shape and product decide, unless the user chose a look.
nonisolated struct PackageArt: Hashable {
    /// The name of a shape in `packages.json`.
    let drawing: String
    /// The name of a palette in `packages.json`.
    let palette: String

    /// Both names have to exist.
    init(_ drawing: String, _ palette: String) {
        self.drawing = drawing
        self.palette = palette
    }

    /// The server chooses in the same way for the web, in `presentation.py`.
    init(shape: PackageShape, look: PackageLook?, productId: UUID) {
        // A newer server may know more colours.
        if let look, look.fits(shape) {
            self.init(look.drawing, look.palette)
            return
        }
        let hash = Self.stableHash(productId)
        // Spaghetti or fish fingers: without a look, the contract does not say which kind of box it is.
        let drawings = shape.drawings
        let drawing = drawings[Int((hash >> 35) % UInt64(drawings.count))]
        let palettes = PackageFile.shared.shapes[drawing]!.palettes
        self.init(drawing, palettes[Int(hash % UInt64(palettes.count))])
    }

    var shape: PackageFile.Shape { PackageFile.shared.shapes[drawing]! }
    var colors: PackageFile.Palette { PackageFile.shared.palettes[palette]! }

    /// At scale 1, in points.
    var size: CGSize { shape.size }

    /// The scale at which it fills the space, but not larger than `limit`.
    func scale(filling space: CGSize, limit: CGFloat = 1.55) -> CGFloat {
        let size = size
        return min(space.width / size.width, space.height / size.height, limit)
    }

    /// FNV-1a. Swift's own hashes differ at every launch.
    static func stableHash(_ id: UUID) -> UInt64 {
        withUnsafeBytes(of: id.uuid) { bytes in
            bytes.reduce(0xcbf2_9ce4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
        }
    }
}

nonisolated extension PackageShape {
    /// Their names in `packages.json`. Only boxes have several.
    var drawings: [String] { self == .box ? ["tall-box", "flat-box"] : [rawValue] }

    /// All that the user can choose from.
    var looks: [PackageLook] {
        drawings.flatMap { drawing in
            PackageFile.shared.shapes[drawing]!.palettes.map { PackageLook(drawing: drawing, palette: $0) }
        }
    }
}

nonisolated extension PackageLook {
    func fits(_ shape: PackageShape?) -> Bool { (shape ?? .other).looks.contains(self) }
}

/// `brand/packages.json`, which `just drawings` makes from the SVGs. See `brand/README.md`.
nonisolated struct PackageFile: Decodable {
    /// Read once, as lists draw many packages while they scroll.
    static let shared: PackageFile = {
        do {
            guard let url = Bundle.main.url(forResource: "packages", withExtension: "json") else {
                throw CocoaError(.fileNoSuchFile)
            }
            return try JSONDecoder().decode(PackageFile.self, from: Data(contentsOf: url))
        } catch {
            fatalError("packages.json cannot be read: \(error)")
        }
    }()

    let metals: Metals
    let palettes: [String: Palette]
    let shapes: [String: Shape]

    struct Metals: Decodable {
        let metal: Metal
        let metalEdge: Metal
    }

    struct Metal: Decodable {
        let color: Color

        private enum CodingKeys: CodingKey { case light, dark }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            color = try Theme.color(
                light: values.decode(Hex.self, forKey: .light).value, dark: values.decode(Hex.self, forKey: .dark).value)
        }
    }

    struct Palette: Decodable {
        let body: Color
        let label: Color
        let detail: Color

        private enum CodingKeys: CodingKey { case body, label, detail }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            body = try Color(hex: values.decode(Hex.self, forKey: .body).value)
            label = try Color(hex: values.decode(Hex.self, forKey: .label).value)
            detail = try Color(hex: values.decode(Hex.self, forKey: .detail).value)
        }
    }

    struct Shape: Decodable {
        let width: CGFloat
        let height: CGFloat
        /// Their order decides which product gets which.
        let palettes: [String]
        /// From back to front.
        let parts: [Part]
        /// The outline of a missing one.
        let missing: Outline

        var size: CGSize { CGSize(width: width, height: height) }
    }

    struct Part: Decodable {
        let path: Outline
        let color: Role
        let opacity: Double?
        /// The width of a line. Without it, the path is filled.
        let stroke: CGFloat?
        /// Whether a line has round ends.
        let round: Bool?
    }

    enum Role: String, Decodable {
        case body, label, detail, metal, metalEdge, white, black
    }

    struct Outline: Decodable {
        let path: Path

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            guard let path = Path(packagePath: try container.decode(String.self)) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a path")
            }
            self.path = path
        }
    }

    /// "#c6cecb"
    private struct Hex: Decodable {
        let value: UInt32

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            guard text.count == 7, text.first == "#", let value = UInt32(text.dropFirst(), radix: 16) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a colour")
            }
            self.value = value
        }
    }

    func color(_ role: Role, in palette: Palette) -> Color {
        switch role {
        case .body: palette.body
        case .label: palette.label
        case .detail: palette.detail
        case .metal: metals.metal.color
        case .metalEdge: metals.metalEdge.color
        case .white: .white
        case .black: .black
        }
    }
}

nonisolated extension Path {
    /// Reads absolute M, L, C and Z, separated by single spaces. Nil for anything else.
    init?(packagePath text: String) {
        self.init()
        var words = text.split(separator: " ", omittingEmptySubsequences: false)[...]
        func point() -> CGPoint? {
            guard let x = words.popFirst().flatMap({ Double($0) }), let y = words.popFirst().flatMap({ Double($0) })
            else { return nil }
            return CGPoint(x: x, y: y)
        }
        while let command = words.popFirst() {
            // Only a move can come first.
            guard command == "M" || !isEmpty else { return nil }
            switch command {
            case "M":
                guard let end = point() else { return nil }
                move(to: end)
            case "L":
                guard let end = point() else { return nil }
                addLine(to: end)
            case "C":
                guard let control1 = point(), let control2 = point(), let end = point() else { return nil }
                addCurve(to: end, control1: control1, control2: control2)
            case "Z":
                closeSubpath()
            default:
                return nil
            }
        }
        if isEmpty { return nil }
    }
}

struct PackageDrawing: View {
    let art: PackageArt
    /// Draws only the dashed outline of a missing item.
    var isMissing = false
    var scale: CGFloat = 1

    var body: some View {
        let size = art.size
        Canvas { context, _ in
            context.scaleBy(x: scale, y: scale)
            if isMissing {
                context.stroke(
                    art.shape.missing.path, with: .color(Theme.ghost),
                    style: StrokeStyle(lineWidth: 1.5, miterLimit: 4, dash: [2.6, 2.2]))
            } else {
                draw(in: context)
            }
        }
        .frame(width: size.width * scale, height: size.height * scale)
        .accessibilityHidden(true)
    }

    private func draw(in context: GraphicsContext) {
        let colors = art.colors
        for part in art.shape.parts {
            let color = PackageFile.shared.color(part.color, in: colors).opacity(part.opacity ?? 1)
            if let width = part.stroke {
                // The miter limit of SVG. SwiftUI's is 10.
                let style = StrokeStyle(lineWidth: width, lineCap: part.round == true ? .round : .butt, miterLimit: 4)
                context.stroke(part.path.path, with: .color(color), style: style)
            } else {
                context.fill(part.path.path, with: .color(color))
            }
        }
    }
}

#Preview {
    let shapes = PackageFile.shared.shapes.sorted { $0.key < $1.key }
    ScrollView {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 100))], spacing: 16) {
            ForEach(shapes, id: \.key) { name, shape in
                HStack(alignment: .bottom) {
                    PackageDrawing(art: PackageArt(name, shape.palettes[0]))
                    PackageDrawing(art: PackageArt(name, shape.palettes[0]), isMissing: true)
                }
            }
        }
    }
}

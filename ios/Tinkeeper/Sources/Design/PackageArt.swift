import SwiftUI

/// The three colours of a drawing: body, label and detail.
nonisolated struct PackageColors: Hashable {
    let body: UInt32
    let label: UInt32
    let detail: UInt32
}

/// What a package looks like, decided by its shape and product alone.
nonisolated struct PackageArt: Hashable {
    enum Drawing: Hashable, CaseIterable {
        case tin, jar, bottle, carton, tallBox, flatBox, bag, tub, tube, tray, parcel
    }

    let drawing: Drawing
    let colors: PackageColors

    init(_ drawing: Drawing, _ colors: PackageColors) {
        self.drawing = drawing
        self.colors = colors
    }

    init(shape: PackageShape, productId: UUID) {
        let hash = Self.stableHash(productId)
        let drawing: Drawing = switch shape {
        case .tin: .tin
        case .jar: .jar
        case .bottle: .bottle
        case .carton: .carton
        // Spaghetti or fish fingers: the contract does not say which kind of box it is.
        case .box: hash >> 35 & 1 == 0 ? .tallBox : .flatBox
        case .bag: .bag
        case .tub: .tub
        case .tube: .tube
        case .tray: .tray
        case .other: .parcel
        }
        let palette = Self.palette(for: drawing)
        self.init(drawing, palette[Int(hash % UInt64(palette.count))])
    }

    /// At scale 1, in points.
    var size: CGSize {
        switch drawing {
        case .tin: CGSize(width: 18, height: 24)
        case .jar: CGSize(width: 20, height: 25)
        case .bottle: CGSize(width: 15, height: 42)
        case .carton: CGSize(width: 17, height: 38)
        case .tallBox: CGSize(width: 12, height: 42)
        case .flatBox: CGSize(width: 34, height: 23)
        case .bag: CGSize(width: 34, height: 34)
        case .tub: CGSize(width: 28, height: 20)
        case .tube: CGSize(width: 14, height: 38)
        case .tray: CGSize(width: 44, height: 22)
        case .parcel: CGSize(width: 22, height: 28)
        }
    }

    /// The scale at which it fills the space, but not larger than `limit`.
    func scale(filling space: CGSize, limit: CGFloat = 1.55) -> CGFloat {
        min(space.width / size.width, space.height / size.height, limit)
    }

    /// FNV-1a. Swift's own hashes differ at every launch.
    static func stableHash(_ id: UUID) -> UInt64 {
        withUnsafeBytes(of: id.uuid) { bytes in
            bytes.reduce(0xcbf2_9ce4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
        }
    }

    static func palette(for drawing: Drawing) -> [PackageColors] {
        switch drawing {
        case .tin: [teal, tomato, plum, amber, navy, basil]
        case .jar: [apricot, honey, berry, olive]
        case .bottle: [wine, bottleGreen, amberGlass, seaGlass]
        case .carton: [apple, milk, orange, blush]
        case .tallBox: [pasta, brick, forest, ochre]
        case .flatBox: [brick, forest, ice, ochre]
        case .bag: [wrap, coffee, pea, frost]
        case .tub: [cream, mint, blush, milk]
        case .tube: [paste, mustard, mint, milk]
        case .tray: [darkEggs, eggs, blueEggs]
        case .parcel: [kraft, sage, slate, clay]
        }
    }

    static let tomato = PackageColors(body: 0xC23B2B, label: 0xF7E9D2, detail: 0x222222)
    static let basil = PackageColors(body: 0x2F7350, label: 0xE8583D, detail: 0x222222)
    static let teal = PackageColors(body: 0x4C8F9B, label: 0xFFFFFF, detail: 0x222222)
    static let amber = PackageColors(body: 0xD39B35, label: 0xFFF2D2, detail: 0x222222)
    static let plum = PackageColors(body: 0x7D4A70, label: 0xF4DDE9, detail: 0x222222)
    static let navy = PackageColors(body: 0x355F96, label: 0xF6E3AE, detail: 0x222222)

    static let apricot = PackageColors(body: 0xE08A2C, label: 0xFDF3DF, detail: 0x4B5A53)
    static let honey = PackageColors(body: 0xD8A021, label: 0xFFF6DC, detail: 0x8A5A12)
    static let berry = PackageColors(body: 0xA83A4E, label: 0xFBEBE6, detail: 0x5E6B65)
    static let olive = PackageColors(body: 0x7C8B3A, label: 0xF7F3DC, detail: 0x4A5426)

    static let bottleGreen = PackageColors(body: 0x4B6B2A, label: 0xF3EAD0, detail: 0x2F3A22)
    static let wine = PackageColors(body: 0x7A3344, label: 0xF5E9DC, detail: 0x4A1D29)
    static let amberGlass = PackageColors(body: 0x9A5F24, label: 0xFAEFD6, detail: 0x5C3711)
    static let seaGlass = PackageColors(body: 0x4F8A80, label: 0xF1F5EC, detail: 0x2C534C)

    static let apple = PackageColors(body: 0x8FAE3A, label: 0xFBF7E4, detail: 0x5F7A1F)
    static let milk = PackageColors(body: 0x7F9DB3, label: 0xF4F1E8, detail: 0x37505F)
    static let orange = PackageColors(body: 0xE39A3B, label: 0xFFF5E0, detail: 0xA8601A)
    static let blush = PackageColors(body: 0xCF7F78, label: 0xFCF0EA, detail: 0x8E423F)

    static let pasta = PackageColors(body: 0x24508F, label: 0xF6E3AE, detail: 0xCF9D3A)
    static let ice = PackageColors(body: 0x2C6EA6, label: 0xCFE6F5, detail: 0xD98F35)
    static let brick = PackageColors(body: 0xB8452F, label: 0xF8E6C8, detail: 0xD39B35)
    static let forest = PackageColors(body: 0x33704F, label: 0xEDF0D2, detail: 0xB99A3E)
    static let ochre = PackageColors(body: 0xC78A2B, label: 0xFFF1CF, detail: 0x9A5F24)

    static let wrap = PackageColors(body: 0xB5532F, label: 0xF6DDCF, detail: 0xE9C78D)
    static let coffee = PackageColors(body: 0x5E4636, label: 0xE9DCCB, detail: 0xA87B52)
    static let pea = PackageColors(body: 0x4F8046, label: 0xDFEBCB, detail: 0x9CC069)
    static let frost = PackageColors(body: 0x3E7CA8, label: 0xDCEBF4, detail: 0xF0D9A8)

    static let cream = PackageColors(body: 0xE3C77E, label: 0xFFF9E8, detail: 0xB0842B)
    static let mint = PackageColors(body: 0x6FA894, label: 0xF2F8F2, detail: 0x3D7463)
    static let paste = PackageColors(body: 0xC23B2B, label: 0xF7E9D2, detail: 0x2F7350)
    static let mustard = PackageColors(body: 0xDDAE34, label: 0xFFF7DD, detail: 0xA33B26)

    static let eggs = PackageColors(body: 0x93A39D, label: 0xD9A066, detail: 0x73857E)
    static let darkEggs = PackageColors(body: 0xA99C88, label: 0xE8CDA8, detail: 0x857861)
    static let blueEggs = PackageColors(body: 0x8197A8, label: 0xE0B184, detail: 0x637A8B)

    static let kraft = PackageColors(body: 0xC09A6B, label: 0xF8EEDC, detail: 0x8A673C)
    static let sage = PackageColors(body: 0x8BA58B, label: 0xF3F6EA, detail: 0x57735A)
    static let slate = PackageColors(body: 0x74889A, label: 0xEEF3F6, detail: 0x495C6C)
    static let clay = PackageColors(body: 0xBE7257, label: 0xFAEBE1, detail: 0x874630)
}

/// Draws in the coordinates of the SVG symbols in `docs/mockups/core-screens.html`.
struct PackageDrawing: View {
    let art: PackageArt
    var isMissing = false
    var scale: CGFloat = 1

    var body: some View {
        Canvas { context, _ in
            context.scaleBy(x: scale, y: scale)
            if isMissing {
                context.stroke(
                    outline, with: .color(Theme.ghost), style: StrokeStyle(lineWidth: 1.5, dash: [2.6, 2.2]))
            } else {
                draw(in: context)
            }
        }
        .frame(width: art.size.width * scale, height: art.size.height * scale)
        .accessibilityHidden(true)
    }

    // MARK: Filled

    private func draw(in context: GraphicsContext) {
        let body = Color(hex: art.colors.body)
        let label = Color(hex: art.colors.label)
        let detail = Color(hex: art.colors.detail)
        func fill(_ path: Path, _ color: Color) { context.fill(path, with: .color(color)) }

        switch art.drawing {
        case .tin:
            fill(box(0.5, 1, 17, 22.5, 1.6), Theme.metal)
            fill(box(0, 0, 18, 2.6, 1.2), Theme.metalEdge)
            fill(box(0, 21.6, 18, 2.4, 1.1), Theme.metalEdge)
            fill(box(0.5, 5, 17, 14.4), body)
            fill(circle(9, 12.2, 3.9), label)
            fill(box(2.4, 2.6, 1.8, 19), .white.opacity(0.28))

        case .jar:
            fill(box(1, 5, 18, 20, 4), body)
            fill(box(2, 0, 16, 5.4, 1.4), detail)
            fill(box(1, 11, 18, 8.6), label)
            fill(box(5, 14.4, 10, 1.8, 0.9), body)

        case .bottle:
            fill(box(5, 0, 5, 4.4, 1), detail)
            fill(bottle(neck: 5.3...9.7, body: 0.5...14.5, top: 4, bottom: 42), body)
            fill(box(0.5, 22, 14, 13), label)
            fill(box(3.5, 25.5, 8, 1.8, 0.9), body)
            fill(box(3.5, 29, 5, 1.8, 0.9), body)

        case .carton:
            fill(box(3, 0, 11, 4), detail)
            fill(polygon((3, 4), (14, 4), (17, 10), (17, 38), (0, 38), (0, 10)), body)
            fill(polygon((3, 4), (14, 4), (17, 10), (0, 10)), .black.opacity(0.14))
            fill(box(0, 17, 17, 11), label)
            fill(circle(8.5, 22.5, 3), detail)

        case .tallBox:
            fill(box(0, 0, 12, 42, 1.2), body)
            fill(corners(0, 0, 12, 3, top: 1.2), .black.opacity(0.16))
            fill(corners(0, 39, 12, 3, bottom: 1.2), .black.opacity(0.16))
            fill(box(2.2, 17, 7.6, 19, 1), label)
            for x in [4.2, 6, 7.8] { line(context, x, 17, 36, detail, 0.7) }
            fill(box(2.2, 8, 7.6, 4, 2), .white)

        case .flatBox:
            fill(box(0, 0, 34, 23, 1.5), body)
            fill(box(0, 14, 34, 9, 1.5), label)
            fill(box(6, 16.5, 13, 4, 1), detail)
            fill(box(4, 4, 14, 2.6, 1.3), .white)

        case .bag:
            fill(box(0, 0, 34, 34, 5), label)
            fill(circle(17, 18.5, 12.5), detail)
            fill(circle(12, 15, 1.4), body.opacity(0.5))
            fill(circle(21, 23, 1.8), body.opacity(0.5))
            fill(circle(22, 14.5, 1), body.opacity(0.5))
            fill(corners(0, 0, 34, 8, top: 5), body)

        case .tub:
            fill(tub, body)
            fill(box(0, 0, 28, 4.2, 1.6), detail)
            fill(polygon((2.2, 7.5), (25.8, 7.5), (24.9, 15), (3.1, 15)), label)
            fill(box(9, 10.3, 10, 1.8, 0.9), body)

        case .tube:
            fill(tube, body)
            fill(box(0, 0, 14, 3, 0.8), .black.opacity(0.16))
            fill(box(3.4, 32, 7.2, 6, 1.2), detail)
            fill(polygon((0.9, 10), (13.1, 10), (12.4, 22), (1.6, 22)), label)
            fill(circle(7, 16, 2.8), body)

        case .tray:
            for x in [7.5, 17.2, 26.8, 36.5] {
                fill(Path(ellipseIn: CGRect(x: x - 4.6, y: 1.5, width: 9.2, height: 13)), label)
            }
            fill(tray, body)
            for x in [12.3, 22, 31.7] { line(context, x, 8, 22, detail, 1.2) }
            fill(polygon((0, 8), (44, 8), (43.5, 10.6), (0.5, 10.6)), detail)

        case .parcel:
            fill(box(0, 0, 22, 28, 2.4), body)
            fill(corners(0, 0, 22, 5, top: 2.4), .black.opacity(0.14))
            fill(box(3.5, 10, 15, 10, 1.4), label)
            fill(box(6, 13, 10, 1.8, 0.9), detail)
            fill(box(6, 16.2, 6, 1.8, 0.9), detail)
        }
    }

    // MARK: Outlines

    private var outline: Path {
        let size = art.size
        return switch art.drawing {
        case .bottle: bottle(neck: 5.5...9.5, body: 1...14, top: 1, bottom: 41)
        case .carton: polygon((3.5, 1), (13.5, 1), (13.5, 4.5), (16, 10), (16, 37), (1, 37), (1, 10), (3.5, 4.5))
        case .jar: box(1.75, 1, 16.5, 23, 3.5)
        case .tub: polygon((1, 1), (27, 1), (25, 19), (3, 19))
        case .tube: polygon((1, 1), (13, 1), (11.5, 32), (10, 37), (4, 37), (2.5, 32))
        case .tray: polygon((1, 6), (43, 6), (40.5, 21), (3.5, 21))
        case .tin, .tallBox, .flatBox, .bag, .parcel:
            box(1, 1, size.width - 2, size.height - 2, art.drawing == .bag ? 4.5 : 2)
        }
    }

    // MARK: Paths

    private var tub: Path {
        Path { path in
            path.move(to: CGPoint(x: 1.4, y: 3))
            path.addLine(to: CGPoint(x: 26.6, y: 3))
            path.addLine(to: CGPoint(x: 24.7, y: 18.2))
            path.addQuadCurve(to: CGPoint(x: 22.7, y: 20), control: CGPoint(x: 24.5, y: 20))
            path.addLine(to: CGPoint(x: 5.3, y: 20))
            path.addQuadCurve(to: CGPoint(x: 3.3, y: 18.2), control: CGPoint(x: 3.5, y: 20))
            path.closeSubpath()
        }
    }

    private var tube: Path { polygon((0, 0.6), (14, 0.6), (12, 29), (10, 33), (4, 33), (2, 29)) }

    private var tray: Path {
        Path { path in
            path.move(to: CGPoint(x: 0, y: 8))
            path.addLine(to: CGPoint(x: 44, y: 8))
            path.addLine(to: CGPoint(x: 41.6, y: 20.2))
            path.addQuadCurve(to: CGPoint(x: 39.5, y: 22), control: CGPoint(x: 41.2, y: 22))
            path.addLine(to: CGPoint(x: 4.5, y: 22))
            path.addQuadCurve(to: CGPoint(x: 2.4, y: 20.2), control: CGPoint(x: 2.8, y: 22))
            path.closeSubpath()
        }
    }

    private func bottle(
        neck: ClosedRange<CGFloat>, body: ClosedRange<CGFloat>, top: CGFloat, bottom: CGFloat
    ) -> Path {
        Path { path in
            path.move(to: CGPoint(x: neck.lowerBound, y: top))
            path.addLine(to: CGPoint(x: neck.upperBound, y: top))
            path.addLine(to: CGPoint(x: neck.upperBound, y: 11.4))
            path.addCurve(
                to: CGPoint(x: body.upperBound, y: 19.6), control1: CGPoint(x: neck.upperBound, y: 14),
                control2: CGPoint(x: body.upperBound, y: 15))
            path.addLine(to: CGPoint(x: body.upperBound, y: bottom - 3))
            path.addQuadCurve(
                to: CGPoint(x: body.upperBound - 3, y: bottom), control: CGPoint(x: body.upperBound, y: bottom))
            path.addLine(to: CGPoint(x: body.lowerBound + 3, y: bottom))
            path.addQuadCurve(
                to: CGPoint(x: body.lowerBound, y: bottom - 3), control: CGPoint(x: body.lowerBound, y: bottom))
            path.addLine(to: CGPoint(x: body.lowerBound, y: 19.6))
            path.addCurve(
                to: CGPoint(x: neck.lowerBound, y: 11.4), control1: CGPoint(x: body.lowerBound, y: 15),
                control2: CGPoint(x: neck.lowerBound, y: 14))
            path.closeSubpath()
        }
    }

    private func box(
        _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ radius: CGFloat = 0
    ) -> Path {
        Path(roundedRect: CGRect(x: x, y: y, width: width, height: height), cornerRadius: radius)
    }

    private func corners(
        _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, top: CGFloat = 0, bottom: CGFloat = 0
    ) -> Path {
        Path(
            roundedRect: CGRect(x: x, y: y, width: width, height: height),
            cornerRadii: RectangleCornerRadii(
                topLeading: top, bottomLeading: bottom, bottomTrailing: bottom, topTrailing: top))
    }

    private func circle(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
    }

    private func polygon(_ points: (CGFloat, CGFloat)...) -> Path {
        Path { path in
            path.addLines(points.map { CGPoint(x: $0.0, y: $0.1) })
            path.closeSubpath()
        }
    }

    private func line(
        _ context: GraphicsContext, _ x: CGFloat, _ from: CGFloat, _ to: CGFloat, _ color: Color, _ width: CGFloat
    ) {
        let path = Path { path in
            path.move(to: CGPoint(x: x, y: from))
            path.addLine(to: CGPoint(x: x, y: to))
        }
        context.stroke(path, with: .color(color), lineWidth: width)
    }
}

#Preview {
    ForEach([false, true], id: \.self) { isMissing in
        HStack(alignment: .bottom) {
            ForEach(PackageArt.Drawing.allCases, id: \.self) { drawing in
                PackageDrawing(art: PackageArt(drawing, PackageArt.palette(for: drawing)[0]), isMissing: isMissing)
            }
        }
    }
}

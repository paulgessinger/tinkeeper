import SwiftUI

/// The smiling tin, from `brand/svg/mark.svg`.
struct AppMark: View {
    var size: CGFloat = 64

    var body: some View {
        Canvas { context, _ in
            context.scaleBy(x: size / 680, y: size / 680)
            context.translateBy(x: -172, y: -158)
            func box(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ radius: CGFloat = 0) -> Path {
                Path(roundedRect: CGRect(x: x, y: y, width: width, height: height), cornerRadius: radius)
            }
            func oval(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: x - width, y: y - height, width: 2 * width, height: 2 * height))
            }
            func fill(_ path: Path, _ hex: UInt32, _ opacity: Double = 1) {
                context.fill(path, with: .color(Color(hex: hex).opacity(opacity)))
            }
            fill(box(260, 186, 504, 626, 40), 0xD3DAD7)
            fill(box(260, 298, 504, 400), 0xC23B2B)
            fill(box(292, 246, 34, 504), 0xFFFFFF, 0.28)
            fill(box(244, 168, 536, 78, 36), 0xA9B5B0)
            fill(box(244, 750, 536, 78, 36), 0xA9B5B0)
            fill(oval(512, 498, 174, 174), 0xF7E9D2)
            fill(oval(396, 538, 26, 26), 0xEF9C86)
            fill(oval(628, 538, 26, 26), 0xEF9C86)
            fill(oval(444, 476, 24, 32), 0x15201B)
            fill(oval(580, 476, 24, 32), 0x15201B)
            let smile = Path { path in
                path.move(to: CGPoint(x: 464, y: 538))
                path.addQuadCurve(to: CGPoint(x: 560, y: 538), control: CGPoint(x: 512, y: 594))
            }
            context.stroke(
                smile, with: .color(Color(hex: 0x15201B)), style: StrokeStyle(lineWidth: 23, lineCap: .round))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

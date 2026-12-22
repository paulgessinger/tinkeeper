import SwiftUI

/// The Shelf colours, from `docs/mockups/core-screens.html`.
enum Theme {
    static let background = color(light: 0xFFFFFF, dark: 0x0A0E0C)
    static let ink = color(light: 0x15201B, dark: 0xEFF4F1)
    static let secondary = color(light: 0x57645D, dark: 0xA0ADA7)
    static let shelf = color(light: 0xBCC7C1, dark: 0x46534C)
    static let hairline = color(light: 0xE1E7E4, dark: 0x232B27)
    static let fill = color(light: 0xEEF2F0, dark: 0x1B2320)
    static let tint = color(light: 0x0F5B46, dark: 0x7FD3B2)
    static let onTint = color(light: 0xFFFFFF, dark: 0x06271C)
    /// Below the minimum.
    static let attention = color(light: 0x855400, dark: 0xF3B72F)
    /// Expiry tags.
    static let tag = Color(hex: 0xF3B72F)
    static let onTag = Color(hex: 0x2A1C00)
    static let metal = color(light: 0xC6CECB, dark: 0xAAB4AF)
    static let metalEdge = color(light: 0xA2ADA8, dark: 0x7E8984)
    /// Outlines of what is missing.
    static let ghost = color(light: 0x7D8A84, dark: 0x82908A)

    /// The sign-in page is green in both appearances.
    static let brand = Color(hex: 0x0F5B46)
    static let brandShelf = Color(hex: 0x2F7A63)

    /// SwiftUI also resolves colours outside the main actor, while it draws animations.
    nonisolated private static func color(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { @Sendable traits in
            UIColor(Color(hex: traits.userInterfaceStyle == .dark ? dark : light))
        })
    }
}

nonisolated extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255)
    }
}

extension Font {
    /// The wide face of titles and counts. Scales with the text size setting.
    static func wide(_ style: Font.TextStyle) -> Font {
        .system(style).weight(.bold).width(.expanded)
    }
}

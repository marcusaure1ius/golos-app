import SwiftUI

private extension Color {
    init(hex: UInt, alpha: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xff) / 255,
                  green: Double((hex >> 8) & 0xff) / 255,
                  blue: Double(hex & 0xff) / 255,
                  opacity: alpha)
    }
}

// Both the project workspace and dictation screens use these exact sRGB
// foregrounds and surfaces. Keep one environment value across hosted views.
public struct GolosPalette: Sendable {
    public let bg, sidebar, content, card, cardSel, border, borderSoft, fieldBorder: Color
    public let ink, muted, muted2, selection, accent, link, btn, btnInk, danger, dangerBg: Color

    public static let light = GolosPalette(
        bg: Color(hex: 0xfbfbfb), sidebar: Color(hex: 0xfbfbfb), content: .white,
        card: .white, cardSel: Color(hex: 0xf3f3f1), border: Color(hex: 0xe6e6e3),
        borderSoft: Color(hex: 0xececea), fieldBorder: Color(hex: 0xd9d9d5),
        ink: Color(hex: 0x1d1d1f), muted: Color(hex: 0x5d5d61), muted2: Color(hex: 0x64646a),
        selection: Color(hex: 0xececea), accent: Color(hex: 0x005bc2), link: Color(hex: 0x005bc2),
        btn: Color(hex: 0x1d1d1f), btnInk: .white, danger: Color(hex: 0xb72f38), dangerBg: Color(hex: 0xfdecec))

    public static let dark = GolosPalette(
        bg: Color(hex: 0x242426), sidebar: Color(hex: 0x242426), content: Color(hex: 0x1c1c1e),
        card: Color(hex: 0x242426), cardSel: Color(hex: 0x2d2d30), border: Color(hex: 0x343436),
        borderSoft: Color(hex: 0x2c2c2e), fieldBorder: Color(hex: 0x3a3a3c),
        ink: Color(hex: 0xf2f2f4), muted: Color(hex: 0xbdbdc2), muted2: Color(hex: 0xaaaab0),
        selection: Color(hex: 0x323234), accent: Color(hex: 0x55adff), link: Color(hex: 0x55adff),
        btn: Color(hex: 0xf2f2f4), btnInk: Color(hex: 0x1a1a1c), danger: Color(hex: 0xff8787), dangerBg: Color(hex: 0x3a2526))

    public static func of(_ scheme: ColorScheme) -> GolosPalette { scheme == .dark ? dark : light }

    public static func adaptive(_ token: KeyPath<GolosPalette, Color>) -> Color {
        let day = NSColor(light[keyPath: token])
        let night = NSColor(dark[keyPath: token])
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? night : day
        })
    }
}

typealias Palette = GolosPalette
private struct PaletteKey: EnvironmentKey { static let defaultValue = Palette.light }
extension EnvironmentValues {
    public var golosPalette: GolosPalette {
        get { self[PaletteKey.self] }
        set { self[PaletteKey.self] = newValue }
    }

    var palette: Palette {
        get { golosPalette }
        set { golosPalette = newValue }
    }
}

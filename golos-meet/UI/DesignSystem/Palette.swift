import DictationKit
import SwiftUI

/// Keep the app's view API independent of the module that owns the tokens.
/// One EnvironmentKey crosses the SwiftUI hosting boundary in both directions.
struct Palette {
    fileprivate let colors: GolosPalette
    static let light = Palette(colors: .light)
    static let dark = Palette(colors: .dark)
    static func of(_ scheme: ColorScheme) -> Palette { scheme == .dark ? dark : light }

    var bg: Color { colors.bg }
    var sidebar: Color { colors.sidebar }
    var content: Color { colors.content }
    var card: Color { colors.card }
    var cardSel: Color { colors.cardSel }
    var border: Color { colors.border }
    var borderSoft: Color { colors.borderSoft }
    var fieldBorder: Color { colors.fieldBorder }
    var ink: Color { colors.ink }
    var muted: Color { colors.muted }
    var muted2: Color { colors.muted2 }
    var selection: Color { colors.selection }
    var accent: Color { colors.accent }
    var link: Color { colors.link }
    var btn: Color { colors.btn }
    var btnInk: Color { colors.btnInk }
    var danger: Color { colors.danger }
    var dangerBg: Color { colors.dangerBg }
}

extension EnvironmentValues {
    var palette: Palette {
        get { Palette(colors: golosPalette) }
        set { golosPalette = newValue.colors }
    }
}

import DictationKit
import SwiftUI
import Testing
@testable import golos_meet

@MainActor @Suite struct TextContrastTests {
    private func luminance(_ color: Color, in scheme: ColorScheme) -> Double {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        let rgb = color.resolve(in: environment)
        return 0.2126 * Double(rgb.linearRed) + 0.7152 * Double(rgb.linearGreen) + 0.0722 * Double(rgb.linearBlue)
    }

    @Test func workspaceAndVoiceResolveTheSameColorsWhenSwitchingTheme() {
        var environment = EnvironmentValues()
        for scheme in [ColorScheme.light, .dark, .light] {
            environment.colorScheme = scheme
            environment.palette = Palette.of(scheme)
            let shared = environment.golosPalette
            for role in [\GolosPalette.muted, \.link, \.danger] {
                let host = luminance(shared[keyPath: role], in: scheme)
                let workspace = luminance(GolosPalette.adaptive(role), in: scheme)
                #expect(abs(host - workspace) < 0.002, "\(scheme) · \(role)")
            }
            environment.golosPalette = scheme == .light ? .dark : .light
            #expect(environment.palette.ink != shared.ink)
        }
    }

    @Test func smallTypeOnCardsAndSelectedRowsStaysReadable() {
        for scheme in [ColorScheme.light, .dark] {
            let p = Palette.of(scheme)
            func check(_ text: String, _ ink: Color, _ surface: String, _ background: Color) {
                let a = luminance(ink, in: scheme), b = luminance(background, in: scheme)
                let contrast = (max(a, b) + 0.05) / (min(a, b) + 0.05)
                #expect(contrast >= 4.5, "\(scheme) · \(text) / \(surface)")
            }
            for (surface, background) in [("window", p.bg), ("sidebar", p.sidebar), ("content", p.content),
                                           ("card", p.card), ("active card", p.cardSel), ("selection", p.selection)] {
                for (name, color) in [("primary", p.ink), ("secondary", p.muted), ("caption", p.muted2),
                                      ("link", p.link), ("accent", p.accent), ("error", p.danger)] {
                    check(name, color, surface, background)
                }
            }
            check("error", p.danger, "notice", p.dangerBg)
            check("button label", p.btnInk, "primary", p.btn)
            check("button label", p.btnInk, "accent", p.accent)
            check("button label", p.btnInk, "destructive", p.danger)
        }
    }
}

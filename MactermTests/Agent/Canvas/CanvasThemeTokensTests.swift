import AppKit
@testable import Macterm
import Testing

struct CanvasThemeTokensTests {
    @Test
    func generates_dark_and_light_tokens_with_escaped_terminal_font() {
        let dark = CanvasThemeTokens.make(
            from: .init(
                isDark: true,
                bg: NSColor(srgbRed: 0.09, green: 0.10, blue: 0.12, alpha: 1),
                fg: NSColor(srgbRed: 0.92, green: 0.93, blue: 0.95, alpha: 1),
                accent: NSColor(srgbRed: 0.38, green: 0.65, blue: 0.98, alpha: 1),
                success: .systemGreen,
                warning: .systemYellow,
                failure: .systemRed,
                search: .systemYellow,
                searchSelected: .systemOrange,
                monoFontFamily: #"Berkeley "Mono""#
            )
        )

        #expect(dark.isDark == true)
        #expect(dark.bg.hasPrefix("#"))
        #expect(dark.bgSolid == dark.bg)
        #expect(dark.monoFontFamily.hasPrefix(#""Berkeley \"Mono\"", "#))
        #expect(dark.monoFontFamily.contains("SF Mono"))

        let light = CanvasThemeTokens.make(
            from: .init(
                isDark: false,
                bg: NSColor(srgbRed: 0.98, green: 0.98, blue: 0.99, alpha: 1),
                fg: NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 1),
                accent: NSColor(srgbRed: 0.12, green: 0.42, blue: 0.88, alpha: 1),
                success: .systemGreen,
                warning: .systemYellow,
                failure: .systemRed,
                search: .systemYellow,
                searchSelected: .systemOrange,
                monoFontFamily: nil
            )
        )

        #expect(light.isDark == false)
        #expect(light.monoFontFamily == "\"SF Mono\", ui-monospace, Menlo, Monaco, monospace")
    }

    @Test
    func enforces_readable_foreground_when_theme_contrast_is_too_low() {
        let bg = NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1)
        let unreadableFg = NSColor(srgbRed: 0.16, green: 0.16, blue: 0.18, alpha: 1)

        let tokens = CanvasThemeTokens.make(
            from: .init(
                isDark: true,
                bg: bg,
                fg: unreadableFg,
                accent: .systemBlue,
                success: .systemGreen,
                warning: .systemYellow,
                failure: .systemRed,
                search: .systemYellow,
                searchSelected: .systemOrange,
                monoFontFamily: nil
            )
        )

        // Low-contrast foreground falls back to high-contrast white.
        #expect(tokens.fg == "#ffffff")
    }

    @Test
    func preserves_transparent_background_when_window_is_translucent() {
        let tokens = CanvasThemeTokens.make(
            from: .init(
                isDark: true,
                bg: NSColor(srgbRed: 0.11, green: 0.12, blue: 0.15, alpha: 0.8),
                fg: .white,
                accent: .systemBlue,
                success: .systemGreen,
                warning: .systemYellow,
                failure: .systemRed,
                search: .systemYellow,
                searchSelected: .systemOrange,
                monoFontFamily: nil,
                isTranslucent: true
            )
        )

        #expect(tokens.bg == "transparent")
        #expect(tokens.bgSolid.hasPrefix("#"))
    }
}

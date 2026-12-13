import AppKit
import Foundation

/// Theme CSS custom properties synced from `MactermTheme` and `TerminalFont`.
struct CanvasThemeTokens: Codable, Equatable {
    var isDark: Bool
    var bg: String
    var bgSolid: String
    var bgElevated: String
    var surface: String
    var surfaceElevated: String
    var surfaceSubtle: String
    var border: String
    var borderStrong: String
    var fg: String
    var fgMuted: String
    var fgDim: String
    var accent: String
    var accentSoft: String
    var success: String
    var successSoft: String
    var warning: String
    var warningSoft: String
    var failure: String
    var failureSoft: String
    var codeBg: String
    var codeBorder: String
    var diffAddBg: String
    var diffAddFg: String
    var diffDelBg: String
    var diffDelFg: String
    var searchBg: String
    var searchSelectedBg: String
    var monoFontFamily: String
    var sansFontFamily: String
    var baseFontSize: Double

    /// Inputs for constructing `CanvasThemeTokens` without reading global Ghostty state.
    struct PaletteInput {
        var isDark: Bool
        var bg: NSColor
        var fg: NSColor
        var accent: NSColor
        var success: NSColor
        var warning: NSColor
        var failure: NSColor
        var search: NSColor
        var searchSelected: NSColor
        var monoFontFamily: String?
        var baseFontSize: Double = 14.5
        var isTranslucent = false
    }

    /// Captures the live Hermit theme colors for `window`.
    @MainActor
    static func current(for window: NSWindow? = nil, baseFontSize: Double = 14.5) -> CanvasThemeTokens {
        let bgColor = window.map { MactermTheme.nsBg(for: $0) } ?? MactermTheme.nsBg
        let fgColor = Self.readableForeground(preferred: MactermTheme.nsFg, background: bgColor)
        let accentColor = MactermTheme.nsAccent
        let successColor = GhosttyApp.shared.paletteColor(at: 2) ?? NSColor.systemGreen
        let warningColor = GhosttyApp.shared.paletteColor(at: 3) ?? NSColor.systemYellow
        let failureColor = GhosttyApp.shared.paletteColor(at: 1) ?? NSColor.systemRed
        let searchColor = MactermTheme.nsSearchTick
        let searchSelectedColor = MactermTheme.nsSearchTickSelected
        let isDark = !bgColor.prefersDarkForeground
        let isTranslucent = Preferences.shared.windowOpacity < 0.999 || bgColor.alphaComponent < 0.999

        return make(
            from: PaletteInput(
                isDark: isDark,
                bg: bgColor,
                fg: fgColor,
                accent: accentColor,
                success: successColor,
                warning: warningColor,
                failure: failureColor,
                search: searchColor,
                searchSelected: searchSelectedColor,
                monoFontFamily: TerminalFont.shared.family,
                baseFontSize: baseFontSize,
                isTranslucent: isTranslucent
            )
        )
    }

    /// Pure token derivation suitable for unit tests without live Ghostty state.
    static func make(from palette: PaletteInput) -> CanvasThemeTokens {
        let isDark = palette.isDark
        let bg = palette.bg
        let safeFg = readableForeground(preferred: palette.fg, background: bg)
        let mutedAlpha = readableMutedAlpha(foreground: safeFg, background: bg, preferredAlpha: 0.68)
        let elevated = blended(base: bg, toward: safeFg, fraction: isDark ? 0.05 : 0.03)
        let codeBg = blended(base: bg, toward: safeFg, fraction: isDark ? 0.06 : 0.04)
        let monoStack = monoFontStack(customFamily: palette.monoFontFamily)
        let sansStack = "-apple-system, BlinkMacSystemFont, \"SF Pro Text\", \"Helvetica Neue\", system-ui, sans-serif"
        let solidBg = cssHex(bg)

        return CanvasThemeTokens(
            isDark: isDark,
            bg: palette.isTranslucent ? "transparent" : solidBg,
            bgSolid: solidBg,
            bgElevated: cssHex(elevated),
            surface: cssRGBA(safeFg, alpha: isDark ? 0.05 : 0.04),
            surfaceElevated: cssRGBA(safeFg, alpha: isDark ? 0.08 : 0.06),
            surfaceSubtle: cssRGBA(safeFg, alpha: isDark ? 0.035 : 0.025),
            border: cssRGBA(safeFg, alpha: isDark ? 0.11 : 0.10),
            borderStrong: cssRGBA(safeFg, alpha: 0.20),
            fg: cssHex(safeFg),
            fgMuted: cssRGBA(safeFg, alpha: mutedAlpha),
            fgDim: cssRGBA(safeFg, alpha: 0.44),
            accent: cssHex(palette.accent),
            accentSoft: cssRGBA(palette.accent, alpha: isDark ? 0.12 : 0.10),
            success: cssHex(palette.success),
            successSoft: cssRGBA(palette.success, alpha: 0.14),
            warning: cssHex(palette.warning),
            warningSoft: cssRGBA(palette.warning, alpha: 0.14),
            failure: cssHex(palette.failure),
            failureSoft: cssRGBA(palette.failure, alpha: 0.14),
            codeBg: cssHex(codeBg),
            codeBorder: cssRGBA(safeFg, alpha: isDark ? 0.11 : 0.10),
            diffAddBg: cssRGBA(palette.success, alpha: 0.14),
            diffAddFg: cssHex(palette.success),
            diffDelBg: cssRGBA(palette.failure, alpha: 0.14),
            diffDelFg: cssHex(palette.failure),
            searchBg: cssRGBA(palette.search, alpha: 0.34),
            searchSelectedBg: cssRGBA(palette.searchSelected, alpha: 0.62),
            monoFontFamily: monoStack,
            sansFontFamily: sansStack,
            baseFontSize: palette.baseFontSize
        )
    }

    static func monoFontStack(customFamily: String?) -> String {
        guard let customFamily = customFamily?.trimmingCharacters(in: .whitespacesAndNewlines),
              !customFamily.isEmpty
        else {
            return "\"SF Mono\", ui-monospace, Menlo, Monaco, monospace"
        }
        let escaped = customFamily
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\", \"SF Mono\", ui-monospace, Menlo, monospace"
    }

    static func cssHex(_ color: NSColor) -> String {
        let rgb = srgbComponents(of: color)
        let red = Int((rgb.red * 255).rounded())
        let green = Int((rgb.green * 255).rounded())
        let blue = Int((rgb.blue * 255).rounded())
        return String(format: "#%02x%02x%02x", red, green, blue)
    }

    static func cssRGBA(_ color: NSColor, alpha: CGFloat) -> String {
        let rgb = srgbComponents(of: color)
        let red = Int((rgb.red * 255).rounded())
        let green = Int((rgb.green * 255).rounded())
        let blue = Int((rgb.blue * 255).rounded())
        let clampedAlpha = max(0, min(1, alpha))
        return String(format: "rgba(%d, %d, %d, %.3f)", red, green, blue, clampedAlpha)
    }

    private static func readableForeground(preferred: NSColor, background: NSColor) -> NSColor {
        guard preferred.contrastRatio(with: background) < 4.5 else { return preferred }
        return background.contrastingMonochromeColor
    }

    /// Ensures muted text meets the WCAG AA 4.5:1 floor even on mid-contrast themes.
    private static func readableMutedAlpha(foreground: NSColor, background: NSColor, preferredAlpha: CGFloat) -> CGFloat {
        var alpha = preferredAlpha
        while alpha < 0.92 {
            let composited = blended(base: background, toward: foreground, fraction: alpha)
            if composited.contrastRatio(with: background) >= 4.5 {
                return alpha
            }
            alpha += 0.06
        }
        return min(alpha, 0.92)
    }

    private static func blended(base: NSColor, toward target: NSColor, fraction: CGFloat) -> NSColor {
        let b = srgbComponents(of: base)
        let t = srgbComponents(of: target)
        let f = max(0, min(1, fraction))
        return NSColor(
            srgbRed: b.red + (t.red - b.red) * f,
            green: b.green + (t.green - b.green) * f,
            blue: b.blue + (t.blue - b.blue) * f,
            alpha: 1
        )
    }

    private struct SRGBComponents {
        var red: CGFloat
        var green: CGFloat
        var blue: CGFloat
    }

    private static func srgbComponents(of color: NSColor) -> SRGBComponents {
        let resolved = color.usingColorSpace(.sRGB) ?? color.usingColorSpace(.deviceRGB)
        guard let resolved else { return SRGBComponents(red: 0, green: 0, blue: 0) }
        return SRGBComponents(
            red: max(0, min(1, resolved.redComponent)),
            green: max(0, min(1, resolved.greenComponent)),
            blue: max(0, min(1, resolved.blueComponent))
        )
    }
}

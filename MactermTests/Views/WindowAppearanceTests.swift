import AppKit
@testable import Macterm
import Testing

@MainActor
struct WindowAppearanceTests {
    private let dark = NSColor(srgbRed: 0.07, green: 0.07, blue: 0.08, alpha: 1)
    private let light = NSColor(srgbRed: 0.98, green: 0.98, blue: 0.97, alpha: 1)

    /// Where the titlebar shows the terminal, the title takes the scheme of
    /// the terminal background, as Ghostty.app's transparent titlebar does.
    @Test
    func theTitleFollowsTheTerminalBackground() {
        #expect(WindowAppearance.titleAppearanceName(background: dark, titlebarBackgroundShown: false) == .darkAqua)
        #expect(WindowAppearance.titleAppearanceName(background: light, titlebarBackgroundShown: false) == .aqua)
    }

    /// Where AppKit paints its own titlebar background, the title is on
    /// chrome and keeps the window's appearance.
    @Test
    func theTitleOnAppKitsTitlebarKeepsTheWindowAppearance() {
        #expect(WindowAppearance.titleAppearanceName(background: dark, titlebarBackgroundShown: true) == nil)
        #expect(WindowAppearance.titleAppearanceName(background: light, titlebarBackgroundShown: true) == nil)
    }

    @Test
    func effectiveCGSBlurRadiusDisablesCGSBlurWhenBackdropLayerIsSupported() {
        #expect(WindowAppearance.effectiveCGSBlurRadius(requested: 50, backdropSupported: true) == 0)
        #expect(WindowAppearance.effectiveCGSBlurRadius(requested: 50, backdropSupported: false) == 50)
        #expect(WindowAppearance.effectiveCGSBlurRadius(requested: -10, backdropSupported: false) == 0)
    }

    @Test
    func backdropBlurGeometryMapsRadiusAndScale() {
        #expect(MactermBackdropBlurView.gaussianInputRadius(for: -5) == 0)
        #expect(MactermBackdropBlurView.gaussianInputRadius(for: 0) == 0)
        #expect(MactermBackdropBlurView.gaussianInputRadius(for: 50) == 25)
        #expect(MactermBackdropBlurView.gaussianInputRadius(for: 100) == 50)

        #expect(MactermBackdropBlurView.backdropScale(for: 0) == 1.0)
        #expect(MactermBackdropBlurView.backdropScale(for: 4) == 1.0)
        #expect(MactermBackdropBlurView.backdropScale(for: 5) == 0.5)
        #expect(MactermBackdropBlurView.backdropScale(for: 12) == 0.5)
        #expect(MactermBackdropBlurView.backdropScale(for: 50) == 0.25)
    }

    @Test
    func backdropBlurViewConfiguresAndDisablesLayerCleanly() throws {
        try #require(MactermBackdropBlurView.isSupported)

        let backdrop = MactermTintBackdropView(topOffset: 0)
        let blurView = backdrop.blurView
        #expect(backdrop.subviews.first === blurView)
        #expect(blurView.hitTest(.zero) == nil)
        #expect(blurView.clipsToBounds)

        backdrop.configure(backgroundColor: dark, backgroundOpacity: 0.8, blurRadius: 50, cornerRadius: 16)
        let layer = try #require(blurView.layer)
        #expect(!blurView.isHidden)
        #expect(layer.masksToBounds)
        #expect(layer.cornerRadius == 16)
        #expect((layer.value(forKey: "windowServerAware") as? Bool) == true)
        #expect((layer.value(forKey: "enabled") as? Bool) == true)
        #expect((layer.value(forKey: "scale") as? CGFloat) == 0.25)
        let filters = try #require(layer.filters as? [NSObject])
        #expect(filters.count == 1)
        let filter = try #require(filters.first)
        #expect((filter.value(forKey: "inputRadius") as? Double) == 25)
        #expect((filter.value(forKey: "inputNormalizeEdges") as? Bool) == true)

        backdrop.configure(backgroundColor: dark, backgroundOpacity: 0.8, blurRadius: 0, cornerRadius: 12)
        #expect(blurView.isHidden)
        #expect(layer.cornerRadius == 12)
        #expect((layer.value(forKey: "enabled") as? Bool) == false)
        #expect(layer.filters?.isEmpty ?? true)
    }
}

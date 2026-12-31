import Foundation

/// One setting that the CLI can read and change (`macterm setting`).
///
/// The name is the storage key without its `macterm.` prefix, so there is no
/// second list of names. A write goes through the `Preferences` property, as
/// Settings does, so the app shows it at once.
@MainActor
struct ControlSetting {
    let name: String
    let about: String
    let type: String
    var choices: [String]?
    var range: ClosedRange<Double>?
    let defaultValue: String
    let read: (Preferences) -> String
    /// False when the text is not a value of this setting. Nothing changes then.
    let write: (Preferences, String) -> Bool

    /// The values that the setting takes, for an error message.
    var accepts: String {
        if let choices { return choices.joined(separator: ", ") }
        if let range { return "a \(type) from \(Self.text(range.lowerBound)) to \(Self.text(range.upperBound))" }
        return type == "text" ? "any text" : type
    }

    static func named(_ name: String) -> ControlSetting? {
        all.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Settings that only the user changes, by prefix, and where.
    static func userOnlyPlace(for name: String) -> String? {
        let places = [
            "passwords.": "Settings → Password Manager",
            "memory.": "Settings → Intelligence",
            "updates.": "Settings → General",
            "extensions.": "Settings → Extensions",
            "agentTools.": "Share Agent Tools",
            "remote.server": "the consent dialog of the host",
        ]
        return places.first { name.lowercased().hasPrefix($0.key.lowercased()) }?.value
    }

    // MARK: - The settings

    private typealias Keys = Preferences.Keys

    static let all: [ControlSetting] = [
        // Window
        number(Keys.windowOpacity, \.windowOpacity, 0 ... 1, "Opacity of the window background. 1 is solid."),
        integer(Keys.windowBlurRadius, \.windowBlurRadius, 0 ... 100, "Blur behind a window that is not solid. 0 is no blur."),
        toggle(
            Keys.windowGlassEnabled,
            \.windowGlassEnabled,
            "Liquid glass instead of blur, on macOS 26 and later. It shows only when window.opacity is below 1."
        ),
        choice(Keys.windowGlassStyle, \.windowGlassStyle, "The liquid glass material."),
        toggle(
            Keys.adaptiveTerminalChromeEnabled,
            \.adaptiveTerminalChromeEnabled,
            "Give the window the background color of the program in the terminal."
        ),
        toggle(Keys.adaptiveIcon, \.adaptiveIcon, "Paint the Dock icon in the colors of the terminal theme."),
        toggle(Keys.hideTitleBar, \.hideTitleBar, "Hide the toolbar, the title and the window buttons."),
        // Sidebar
        text(Keys.projectIconSymbol, \.projectIconSymbol, choices: Preferences.projectIconChoices, "Icon of each project."),
        text(Keys.tabIconSymbol, \.tabIconSymbol, choices: Preferences.tabIconChoices, "Icon of each tab with no coding agent."),
        choice(Keys.sidebarIconSize, \.sidebarIconSize, "Size of the sidebar icons."),
        toggle(Keys.showAgentIcons, \.showAgentIcons, "Show the logo of the coding agent that runs in a tab."),
        toggle(
            Keys.showTabStatusIndicator,
            \.showTabStatusIndicator,
            "Show the counts, the agent captions and the status of the tabs in the sidebar."
        ),
        toggle(Keys.showNewProjectButton, \.showNewProjectButton, "Show the New Project button."),
        toggle(Keys.showProjectNewTabButton, \.showProjectNewTabButton, "Show the new tab button of each project."),
        toggle(Keys.peekSidebarWhenHidden, \.peekSidebarWhenHidden, "Show a hidden sidebar while the pointer is at the window edge."),
        choice(Keys.sidebarPeekStyle, \.sidebarPeekStyle, "How a hidden sidebar shows at the window edge."),
        // Toolbar and tabs
        choice(Keys.tabSwitcherVisibility, \.tabSwitcherVisibility, "When the numbered tab switcher shows in the toolbar."),
        choice(Keys.tabSwitcherPosition, \.tabSwitcherPosition, "The side of the toolbar that has the tab switcher."),
        toggle(Keys.showProjectInsightsButton, \.showProjectInsightsButton, "Show the Project Insights button in the toolbar."),
        toggle(Keys.showTabSwitcherOverlay, \.showTabSwitcherOverlay, "Show previews while you cycle through recent tabs."),
        integer(
            Keys.recentTabCandidates,
            \.recentTabCandidates,
            0 ... 100,
            "How many recent tabs the Recent Tab keybind cycles through. 0 is every tab."
        ),
        // Terminal
        toggle(Keys.limitAgentWidth, \.limitAgentWidth, "Limit the width of the terminal while a coding agent runs in it."),
        toggle(Keys.autoTiling, \.autoTilingEnabled, "Give the panes of a tab equal sizes after each split and close."),
        toggle(Keys.animatedSplits, \.animatedSplits, "Animate splits."),
        toggle(Keys.smoothScrolling, \.smoothScrolling, "Scroll by pixels instead of by rows."),
        toggle(Keys.snapScrollToRow, \.snapScrollToRow, "End a smooth scroll on a full row."),
        toggle(Keys.smoothCursor, \.smoothCursor, "Animate the movement of the cursor."),
        toggle(Keys.cursorMorph, \.cursorMorph, "Stretch a block cursor while it moves. It needs terminal.smoothCursor."),
        toggle(Keys.cursorTrail, \.cursorTrail, "Draw a trail behind the cursor."),
        choice(Keys.copyModeKeymap, \.copyModeKeymap, "The keys of copy mode."),
        text(Keys.passthroughPrograms, \.passthroughPrograms, "Programs that get a keybind before Macterm does."),
        choice(Keys.textFilePlacement, \.textFilePlacement, "Where a text file from Finder opens."),
        // Projects
        toggle(Keys.autoAssignProjectColors, \.autoAssignProjectColors, "Give each new project a color tag."),
        toggle(Keys.reconnectRemotePanes, \.reconnectRemotePanes, "Connect a remote pane again after its connection stops."),
        // Quick terminal
        number(Keys.quickTerminalWidth, \.quickTerminalWidthFraction, 0.2 ... 1, "Width of the quick terminal, as a part of the display."),
        number(
            Keys.quickTerminalHeight,
            \.quickTerminalHeightFraction,
            0.2 ... 1,
            "Height of the quick terminal, as a part of the display."
        ),
        choice(Keys.quickTerminalSizeMode, \.quickTerminalSizeMode, "Use the two sizes above, or the last size that the user gave it."),
        number(Keys.quickTerminalFixedX, \.quickTerminalFixedX, 0 ... 1, "Horizontal position of the quick terminal. 0.5 is the center."),
        number(Keys.quickTerminalFixedY, \.quickTerminalFixedY, 0 ... 1, "Vertical position of the quick terminal. 0.5 is the center."),
        choice(
            Keys.quickTerminalPositionMode,
            \.quickTerminalPositionMode,
            "Use the two positions above, or the last place that the user gave it."
        ),
    ]

    // MARK: - Kinds

    private static func toggle(
        _ key: PreferenceStorageKey<Bool>, _ path: ReferenceWritableKeyPath<Preferences, Bool>, _ about: String
    ) -> ControlSetting {
        ControlSetting(
            name: shortName(key.name), about: about, type: "on or off", choices: ["on", "off"], defaultValue: onOff(key.defaultValue),
            read: { onOff($0[keyPath: path]) },
            write: { preferences, text in
                switch text.lowercased() {
                case "on",
                     "true",
                     "yes": preferences[keyPath: path] = true
                case "off",
                     "false",
                     "no": preferences[keyPath: path] = false
                default: return false
                }
                return true
            }
        )
    }

    private static func choice<Value: PreferenceValue & RawRepresentable & CaseIterable>(
        _ key: PreferenceStorageKey<Value>, _ path: ReferenceWritableKeyPath<Preferences, Value>, _ about: String
    ) -> ControlSetting where Value.RawValue == String {
        ControlSetting(
            name: shortName(key.name), about: about, type: "choice", choices: Value.allCases.map(\.rawValue),
            defaultValue: key.defaultValue.rawValue,
            read: { $0[keyPath: path].rawValue },
            write: { preferences, text in
                guard let value = Value(rawValue: text) else { return false }
                preferences[keyPath: path] = value
                return true
            }
        )
    }

    private static func text(
        _ key: PreferenceStorageKey<String>, _ path: ReferenceWritableKeyPath<Preferences, String>,
        choices: [String]? = nil, _ about: String
    ) -> ControlSetting {
        ControlSetting(
            name: shortName(key.name), about: about, type: choices == nil ? "text" : "choice", choices: choices,
            defaultValue: key.defaultValue,
            read: { $0[keyPath: path] },
            write: { preferences, text in
                guard choices?.contains(text) != false else { return false }
                preferences[keyPath: path] = text
                return true
            }
        )
    }

    private static func number(
        _ key: PreferenceStorageKey<Double>, _ path: ReferenceWritableKeyPath<Preferences, Double>,
        _ range: ClosedRange<Double>, _ about: String
    ) -> ControlSetting {
        ControlSetting(
            name: shortName(key.name), about: about, type: "number", range: range, defaultValue: Self.text(key.defaultValue),
            read: { Self.text($0[keyPath: path]) },
            write: { preferences, text in
                guard let value = Double(text), range.contains(value) else { return false }
                preferences[keyPath: path] = value
                return true
            }
        )
    }

    private static func integer(
        _ key: PreferenceStorageKey<Int>, _ path: ReferenceWritableKeyPath<Preferences, Int>,
        _ range: ClosedRange<Int>, _ about: String
    ) -> ControlSetting {
        ControlSetting(
            name: shortName(key.name), about: about, type: "whole number",
            range: Double(range.lowerBound) ... Double(range.upperBound), defaultValue: String(key.defaultValue),
            read: { String($0[keyPath: path]) },
            write: { preferences, text in
                guard let value = Int(text), range.contains(value) else { return false }
                preferences[keyPath: path] = value
                return true
            }
        )
    }

    private static func shortName(_ key: String) -> String {
        key.hasPrefix("macterm.") ? String(key.dropFirst("macterm.".count)) : key
    }

    private static func onOff(_ value: Bool) -> String {
        value ? "on" : "off"
    }

    private static func text(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(value)
    }
}

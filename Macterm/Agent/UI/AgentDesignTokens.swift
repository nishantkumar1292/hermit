import AppKit
import SwiftUI

/// Design tokens for the native macOS Agent Canvas chrome.
///
/// All colors derive from `MactermTheme` (except brand glyphs from `AgentIcon`),
/// and all monospace text uses `Font.terminal` so the canvas chrome matches the
/// active Ghostty theme in both light and dark appearances.
@MainActor
enum AgentDesignTokens {
    /// Height of the hairline top bar above the canvas.
    static let headerHeight: CGFloat = 36
    /// Maximum readable measure for the floating composer and prompt cards,
    /// matching `--measure: 688px` in `canvas.css` so composer and prose edges align exactly.
    static let contentMaxWidth: CGFloat = 688
    /// Corner radius of the floating composer card and prompt cards.
    static let cardCornerRadius: CGFloat = 14
    /// Corner radius for compact control pills and chips.
    static let pillCornerRadius: CGFloat = 8
    /// Corner radius for inspector card rows (matches `ProjectMemoryPanel.rowCornerRadius`).
    static let inspectorCardCornerRadius: CGFloat = 12
    /// Width of the trailing Inspector glass drawer (matches `ProjectMemoryPanel.width`).
    static let inspectorWidth: CGFloat = 320
    /// Horizontal outer gutter around floating cards, matching `.canvas-measure` 24px padding.
    static let horizontalInset: CGFloat = 24
    /// Default height of the slide-up inline PTY drawer.
    static let inlinePTYDefaultHeight: CGFloat = 240
    /// Allowed vertical bounds when dragging the inline PTY drawer handle.
    static let inlinePTYMinHeight: CGFloat = 160
    static let inlinePTYMaxHeight: CGFloat = 420

    /// Crisp spring tuned to feel responsive like Linear and calm like Things 3.
    static var panelSpring: Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? nil
            : .spring(response: 0.26, dampingFraction: 0.86)
    }

    static var microSpring: Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? nil
            : .spring(response: 0.18, dampingFraction: 0.9)
    }

    static func statusColor(for state: AgentRunState) -> Color {
        switch state {
        case .idle:
            MactermTheme.fgDim
        case .running:
            MactermTheme.accent
        case .awaitingInput:
            MactermTheme.warning
        case .error:
            MactermTheme.failure
        }
    }

    static func statusColor(for status: AgentSubagentStatus) -> Color {
        switch status {
        case .running:
            MactermTheme.accent
        case .waiting:
            MactermTheme.warning
        case .done:
            MactermTheme.success
        case .failed:
            MactermTheme.failure
        }
    }

    static func riskColor(for level: AgentRiskLevel) -> Color {
        switch level {
        case .low:
            MactermTheme.success
        case .medium:
            MactermTheme.warning
        case .high:
            MactermTheme.failure
        }
    }

    static func harnessIconView(_ kind: AgentHarnessKind, size: CGFloat = 14, tint: Color? = nil) -> some View {
        Group {
            if let icon = kind.agentIcon, let nsImage = NSImage(named: icon.rawValue) {
                Image(nsImage: nsImage)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size, height: size)
                    .foregroundStyle(tint ?? icon.brandColor)
            } else {
                Image(systemName: fallbackSymbol(for: kind))
                    .font(.system(size: max(10, size - 1), weight: .medium))
                    .foregroundStyle(tint ?? kind.agentIcon?.brandColor ?? MactermTheme.accent)
                    .frame(width: size, height: size)
            }
        }
    }

    private static func fallbackSymbol(for kind: AgentHarnessKind) -> String {
        switch kind {
        case .codex: "terminal"
        case .claude: "sparkles"
        case .antigravity: "atom"
        case .acp: "bolt.horizontal"
        case .genericPTY: "apple.terminal"
        }
    }

    static func localizedConnectionMode(_ mode: AgentConnectionMode) -> String {
        switch mode {
        case .nativeProtocol:
            String(localized: "Native Protocol", comment: "Agent connection mode: direct structured protocol")
        case .companionJSONL:
            String(localized: "Live Companion", comment: "Agent connection mode: tailing local session logs")
        case .companionPTYFallback:
            String(localized: "PTY Fallback", comment: "Agent connection mode: reading terminal output")
        }
    }

    static func localizedRunState(_ state: AgentRunState) -> String {
        switch state {
        case .idle:
            String(localized: "Idle", comment: "Agent session status: idle")
        case .running:
            String(localized: "Running")
        case .awaitingInput:
            String(
                localized: "Needs You",
                comment: "Tooltip and VoiceOver label of a tab whose AI agent waits for an answer. A state, not a button"
            )
        case .error:
            String(localized: "Failed", comment: "Tooltip of a tab whose command failed")
        }
    }

    static func localizedSubagentStatus(_ status: AgentSubagentStatus) -> String {
        switch status {
        case .running:
            String(localized: "Running")
        case .waiting:
            String(localized: "Waiting", comment: "Subagent status: waiting for messages or input")
        case .done:
            String(
                localized: "tab.status.done",
                defaultValue: "Done",
                comment: "Tooltip of a tab whose command finished. A state, not a button"
            )
        case .failed:
            String(localized: "Failed", comment: "Tooltip of a tab whose command failed")
        }
    }

    static func localizedApprovalPolicy(_ policy: AgentApprovalPolicy) -> String {
        switch policy {
        case .untrusted:
            String(localized: "Ask Always", comment: "Agent approval policy: always ask before commands or edits")
        case .onRequest:
            String(localized: "On Request", comment: "Agent approval policy: ask when the agent requests permission")
        case .autoApprove:
            String(localized: "Auto-Approve", comment: "Agent approval policy: approve routine edits automatically")
        case .never:
            String(localized: "Never Ask", comment: "Agent approval policy: run without approval prompts")
        }
    }

    static func localizedEffort(_ effort: AgentReasoningEffort) -> String {
        switch effort {
        case .minimal:
            String(localized: "agent.effort.minimal", defaultValue: "Minimal", comment: "Reasoning effort level")
        case .low:
            String(localized: "agent.effort.low", defaultValue: "Low", comment: "Reasoning effort level")
        case .medium:
            String(localized: "agent.effort.medium", defaultValue: "Medium", comment: "Reasoning effort level")
        case .high:
            String(localized: "agent.effort.high", defaultValue: "High", comment: "Reasoning effort level")
        case .xhigh:
            String(localized: "agent.effort.xhigh", defaultValue: "XHigh", comment: "Reasoning effort level: extra high")
        case .max:
            String(localized: "agent.effort.max", defaultValue: "Max", comment: "Reasoning effort level: maximum")
        }
    }

    static func formatTokenCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000)
        }
        if count >= 1000 {
            return String(format: "%.1fk", Double(count) / 1000)
        }
        return "\(count)"
    }
}

/// Subtle hairline press feedback matching `ProjectMemoryPanel`'s card buttons.
struct AgentCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.65 : 1)
            .scaleEffect(configuration.isPressed ? 0.99 : 1)
            .animation(AgentDesignTokens.microSpring, value: configuration.isPressed)
    }
}

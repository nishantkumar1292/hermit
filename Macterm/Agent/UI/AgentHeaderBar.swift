import AppKit
import SwiftUI

/// Minimal 36pt hairline header bar above the Rich Agent Canvas.
///
/// Displays the harness identity, parent/subagent breadcrumb trail, live
/// run status, active model/effort capsule, Raw PTY toggle (`⌘⇧M`),
/// Peek PTY drawer toggle (`⌘⇧P`), and Inspector drawer toggle (`⌘⇧I`).
struct AgentHeaderBar: View {
    let session: AgentSessionState
    let hasLivePTY: Bool
    let isInlinePTYVisible: Bool
    let isInspectorVisible: Bool
    let isZoomed: Bool
    let onNavigateBreadcrumb: (String?) -> Void
    let onToggleRawPTY: () -> Void
    let onTogglePeekPTY: () -> Void
    let onToggleInspector: () -> Void
    let onOpenChangesInspector: () -> Void
    let onOpenAgentsInspector: () -> Void
    let onToggleSearch: () -> Void
    let onExitZoom: () -> Void

    private var activeSession: AgentSessionState {
        session.activeSession
    }

    private var hasTurns: Bool {
        !activeSession.turns.isEmpty
    }

    private var totalAdditions: Int {
        session.changedFiles.reduce(0) { $0 + $1.additions }
    }

    private var totalDeletions: Int {
        session.changedFiles.reduce(0) { $0 + $1.deletions }
    }

    private var activeSubagentCount: Int {
        max(session.subagents.count, session.swarm?.members.count ?? 0)
    }

    private var runningSubagentCount: Int {
        max(session.runningSubagentCount, session.activeSwarmWorkerCount)
    }

    var body: some View {
        HStack(spacing: 10) {
            // Leading: harness glyph + session / subagent breadcrumb + live status indicator.
            HStack(spacing: 8) {
                AgentDesignTokens.harnessIconView(activeSession.harnessKind, size: 13, tint: MactermTheme.fgMuted)

                AgentSubagentBreadcrumb(
                    items: session.breadcrumbChain,
                    onSelect: onNavigateBreadcrumb
                )

                statusPill
            }
            .layoutPriority(1)

            Spacer(minLength: 8)

            // Trailing: subtle model/effort capsule, Codex-style diff pill, subagent pill, search, PTY, Inspector.
            HStack(spacing: 6) {
                if hasTurns, let modelCapsuleText {
                    modelCapsule(modelCapsuleText)
                }

                if !session.changedFiles.isEmpty {
                    changesCounterPill
                }

                if activeSubagentCount > 0 {
                    subagentCounterPill
                }

                if isZoomed {
                    ZoomIndicator(onExit: onExitZoom)
                }

                if hasTurns {
                    headerIconButton(
                        systemImage: "magnifyingglass",
                        isActive: false,
                        help: String(localized: "Find in canvas (⌘F)"),
                        action: onToggleSearch
                    )
                }

                if hasLivePTY, hasTurns || isInlinePTYVisible {
                    headerIconButton(
                        systemImage: isInlinePTYVisible ? "rectangle.bottomhalf.inset.filled" : "rectangle.bottomhalf.filled",
                        isActive: isInlinePTYVisible,
                        help: String(localized: "Peek Raw Terminal (⇧⌘P)"),
                        action: onTogglePeekPTY
                    )
                }

                rawPTYButton

                headerIconButton(
                    systemImage: isInspectorVisible ? "sidebar.right" : "sidebar.trailing",
                    isActive: isInspectorVisible,
                    help: String(localized: "Toggle Agent Inspector (⇧⌘I)"),
                    action: onToggleInspector
                )
            }
        }
        .padding(.horizontal, 14)
        .frame(height: AgentDesignTokens.headerHeight)
        .background(MactermTheme.bg.opacity(0.92))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(MactermTheme.border)
                .frame(height: 1)
        }
    }

    @ViewBuilder
    private var statusPill: some View {
        switch activeSession.runState {
        case .running:
            HStack(spacing: 5) {
                StatusSpinner(isSpinning: true, controlSize: .mini, isOnAccent: false)
                    .frame(width: 10, height: 10)
                Text(AgentDesignTokens.localizedRunState(.running))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MactermTheme.fgMuted)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(MactermTheme.accentSoft, in: Capsule())
        case .awaitingInput:
            HStack(spacing: 4) {
                Circle()
                    .fill(MactermTheme.warning)
                    .frame(width: 6, height: 6)
                Text(AgentDesignTokens.localizedRunState(.awaitingInput))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MactermTheme.warning)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(MactermTheme.warning.opacity(0.14), in: Capsule())
        case .error:
            HStack(spacing: 4) {
                Circle()
                    .fill(MactermTheme.failure)
                    .frame(width: 6, height: 6)
                Text(AgentDesignTokens.localizedRunState(.error("")))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MactermTheme.failure)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(MactermTheme.failure.opacity(0.14), in: Capsule())
        case .idle:
            EmptyView()
        }
    }

    private var modelCapsuleText: String? {
        let model = activeSession.modelName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effort = activeSession.reasoningEffort.map(AgentDesignTokens.localizedEffort)
        switch (model, effort) {
        case let (model?, effort?) where !model.isEmpty:
            return "\(model) · \(effort)"
        case let (model?, nil) where !model.isEmpty:
            return model
        case let (nil, effort?):
            return effort
        default:
            return nil
        }
    }

    private func modelCapsule(_ label: String) -> some View {
        Text(verbatim: label)
            .font(.terminal(size: 10.5, weight: .medium))
            .foregroundStyle(MactermTheme.fgMuted)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(MactermTheme.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(MactermTheme.border, lineWidth: 1))
            .frame(maxWidth: 200)
    }

    private var changesCounterPill: some View {
        Button(action: onOpenChangesInspector) {
            HStack(spacing: 5) {
                Image(systemName: "doc.badge.plus")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(MactermTheme.fgMuted)
                if totalAdditions > 0 || totalDeletions > 0 {
                    if totalAdditions > 0 {
                        Text(verbatim: "+\(totalAdditions)")
                            .font(.terminal(size: 10.5, weight: .semibold))
                            .foregroundStyle(MactermTheme.success)
                    }
                    if totalDeletions > 0 {
                        Text(verbatim: "-\(totalDeletions)")
                            .font(.terminal(size: 10.5, weight: .semibold))
                            .foregroundStyle(MactermTheme.failure)
                    }
                } else {
                    Text(verbatim: "\(session.changedFiles.count)")
                        .font(.terminal(size: 10.5, weight: .medium))
                        .foregroundStyle(MactermTheme.fgMuted)
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(MactermTheme.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(MactermTheme.border, lineWidth: 1))
        }
        .buttonStyle(AgentCardButtonStyle())
        .help(String(localized: "Inspect modified files"))
    }

    private var subagentCounterPill: some View {
        Button(action: onOpenAgentsInspector) {
            HStack(spacing: 4) {
                if runningSubagentCount > 0 {
                    Circle()
                        .fill(MactermTheme.accent)
                        .frame(width: 6, height: 6)
                } else {
                    Image(systemName: "person.2")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(MactermTheme.fgMuted)
                }
                if session.swarm != nil {
                    Text(verbatim: "\(activeSubagentCount)")
                        .font(.terminal(size: 10.5, weight: .semibold))
                        .foregroundStyle(MactermTheme.fg)
                } else {
                    Text(verbatim: "\(activeSubagentCount)")
                        .font(.terminal(size: 10.5, weight: .medium))
                        .foregroundStyle(MactermTheme.fgMuted)
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                runningSubagentCount > 0 ? MactermTheme.accentSoft : MactermTheme.surface,
                in: Capsule()
            )
            .overlay(Capsule().strokeBorder(MactermTheme.border, lineWidth: 1))
        }
        .buttonStyle(AgentCardButtonStyle())
        .help(String(localized: "Show active subagents and Swarm workers (⇧⌘I)"))
    }

    private var rawPTYButton: some View {
        Button(action: onToggleRawPTY) {
            HStack(spacing: 4) {
                Image(systemName: "terminal")
                    .font(.system(size: 10.5, weight: .medium))
                Text("Raw PTY")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(MactermTheme.fg)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(MactermTheme.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(MactermTheme.border, lineWidth: 1))
        }
        .buttonStyle(AgentCardButtonStyle())
        .help(String(localized: "Switch to raw terminal (⇧⌘M)"))
    }

    private func headerIconButton(
        systemImage: String,
        isActive: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isActive ? MactermTheme.accent : MactermTheme.fgMuted)
                .frame(width: 24, height: 24)
                .background(
                    isActive ? MactermTheme.accentSoft : MactermTheme.surface,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(isActive ? MactermTheme.accent.opacity(0.35) : MactermTheme.border, lineWidth: 1)
                )
        }
        .buttonStyle(AgentCardButtonStyle())
        .help(help)
    }
}

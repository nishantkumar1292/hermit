import AppKit
import SwiftUI

/// Segmented sections inside the trailing Agent Inspector glass panel.
enum AgentInspectorTab: String, CaseIterable, Identifiable {
    case agents
    case skills
    case changes
    case session

    var id: String { rawValue }

    var title: String {
        switch self {
        case .agents: String(localized: "Agents", comment: "Agent inspector tab: subagents and Swarm")
        case .skills: String(localized: "Skills", comment: "Agent inspector tab: skills and slash commands")
        case .changes: String(localized: "Changes", comment: "Agent inspector tab: modified files and diffs")
        case .session: String(localized: "Session", comment: "Agent inspector tab: session metadata and actions")
        }
    }

    var systemImage: String {
        switch self {
        case .agents: "person.2"
        case .skills: "sparkles"
        case .changes: "doc.badge.plus"
        case .session: "info.circle"
        }
    }
}

/// Trailing glass side panel matching Hermit's `ProjectMemoryPanel` chrome
/// (`glassPanel`, `GlassPanelMetrics.sidePanelCornerRadius`, `sidePanelInset`).
struct AgentInspectorDrawer: View {
    let session: AgentSessionState
    let hasLivePTY: Bool
    let onInspectSubagent: (String) -> Void
    let onReturnToRoot: () -> Void
    let onUseSkill: (String) -> Void
    let onUseSlashCommand: (String) -> Void
    let onOpenFile: (String, Int?) -> Void
    let onRefreshSkills: () -> Void
    let onCopyMarkdown: () -> Void
    let onOpenRawPTY: () -> Void
    let onTogglePeekPTY: () -> Void
    let onClose: () -> Void

    @State
    private var selectedTab: AgentInspectorTab = .agents
    @State
    private var expandedDiffPaths: Set<String> = []
    @State
    private var copiedSessionID = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            tabPicker
            Divider()
                .overlay(MactermTheme.border)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch selectedTab {
                    case .agents:
                        agentsContent
                    case .skills:
                        skillsContent
                    case .changes:
                        changesContent
                    case .session:
                        sessionContent
                    }
                }
                .padding(.bottom, 12)
            }
            .scrollIndicators(.never)
        }
        .padding(14)
        .frame(width: AgentDesignTokens.inspectorWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .glassPanel(cornerRadius: GlassPanelMetrics.sidePanelCornerRadius)
        .padding(GlassPanelMetrics.sidePanelInset)
    }

    // MARK: - Header & Tabs

    private var header: some View {
        HStack(spacing: 8) {
            AgentDesignTokens.harnessIconView(session.harnessKind, size: 15)
            Text("Inspector")
                .font(.headline)
                .foregroundStyle(MactermTheme.fg)
            Spacer(minLength: 0)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MactermTheme.fgMuted)
                    .frame(width: 22, height: 22)
                    .background(MactermTheme.surface, in: Circle())
            }
            .buttonStyle(AgentCardButtonStyle())
            .help(String(localized: "Close Agent Inspector (⇧⌘I)"))
        }
    }

    private var tabPicker: some View {
        HStack(spacing: 4) {
            ForEach(AgentInspectorTab.allCases) { tab in
                let isSelected = selectedTab == tab
                let badgeCount = countBadge(for: tab)
                Button {
                    selectedTab = tab
                } label: {
                    HStack(spacing: 3) {
                        Text(tab.title)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                        if badgeCount > 0 {
                            Text(verbatim: "\(badgeCount)")
                                .font(.terminal(size: 9.5, weight: .semibold))
                                .foregroundStyle(isSelected ? MactermTheme.accent : MactermTheme.fgDim)
                        }
                    }
                    .foregroundStyle(isSelected ? MactermTheme.fg : MactermTheme.fgMuted)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background(
                        isSelected ? MactermTheme.surface : Color.clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(isSelected ? MactermTheme.border : Color.clear, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(MactermTheme.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func countBadge(for tab: AgentInspectorTab) -> Int {
        switch tab {
        case .agents:
            max(session.subagents.count, session.swarm?.members.count ?? 0)
        case .skills:
            session.recommendedSkills.count
        case .changes:
            session.changedFiles.count
        case .session:
            0
        }
    }

    // MARK: - 1. Agents & Swarm

    @ViewBuilder
    private var agentsContent: some View {
        if let swarm = session.swarm {
            swarmSection(swarm)
        }

        inspectorSection(String(localized: "Subagents")) {
            if session.subagents.isEmpty {
                emptyNote(String(localized: "No subagents spawned in this session yet."))
            } else {
                VStack(spacing: 6) {
                    if session.activeSubagentID != nil {
                        Button(action: onReturnToRoot) {
                            HStack(spacing: 8) {
                                Image(systemName: "arrow.uturn.backward")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(MactermTheme.accent)
                                Text("Return to Root Session")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(MactermTheme.fg)
                                Spacer(minLength: 0)
                            }
                            .inspectorCard(fill: MactermTheme.accentSoft)
                        }
                        .buttonStyle(AgentCardButtonStyle())
                    }

                    ForEach(orderedSubagents, id: \.subagent.id) { entry in
                        subagentRow(entry.subagent, depth: entry.depth)
                    }
                }
            }
        }
    }

    private var orderedSubagents: [(subagent: AgentSubagent, depth: Int)] {
        let byID = Dictionary(uniqueKeysWithValues: session.subagents.map { ($0.id, $0) })
        let roots = session.subagents.filter { subagent in
            guard let parentID = subagent.parentID else { return true }
            return byID[parentID] == nil
        }
        var result: [(AgentSubagent, Int)] = []
        var visited: Set<String> = []

        func appendNode(_ node: AgentSubagent, depth: Int) {
            guard visited.insert(node.id).inserted else { return }
            result.append((node, depth))
            for child in session.subagents where child.parentID == node.id {
                appendNode(child, depth: min(depth + 1, 3))
            }
        }

        for root in roots {
            appendNode(root, depth: 0)
        }
        for leftover in session.subagents where !visited.contains(leftover.id) {
            appendNode(leftover, depth: 0)
        }
        return result
    }

    private func subagentRow(_ subagent: AgentSubagent, depth: Int) -> some View {
        let isFocused = session.activeSubagentID == subagent.id
        return Button {
            onInspectSubagent(subagent.id)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                subagentStatusGlyph(subagent.status)
                    .padding(.top, 3)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(verbatim: subagent.name)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(MactermTheme.fg)
                            .lineLimit(1)
                        if let role = subagent.role, !role.isEmpty {
                            Text(verbatim: role)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(MactermTheme.fgMuted)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(MactermTheme.surface, in: Capsule())
                        }
                    }

                    if let activity = subagent.currentActivity, !activity.isEmpty {
                        Text(verbatim: activity)
                            .font(.system(size: 11))
                            .foregroundStyle(MactermTheme.fgMuted)
                            .lineLimit(2)
                    }

                    HStack(spacing: 8) {
                        Text(AgentDesignTokens.localizedSubagentStatus(subagent.status))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(AgentDesignTokens.statusColor(for: subagent.status))
                        if let model = subagent.modelName, !model.isEmpty {
                            Text(verbatim: model)
                                .font(.terminal(size: 10))
                                .foregroundStyle(MactermTheme.fgDim)
                                .lineLimit(1)
                        }
                        if subagent.stepCount > 0 {
                            Text("\(subagent.stepCount) steps")
                                .font(.system(size: 10))
                                .foregroundStyle(MactermTheme.fgDim)
                        }
                    }
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(MactermTheme.fgDim)
                    .padding(.top, 3)
            }
            .inspectorCard(fill: isFocused ? MactermTheme.accentSoft : nil)
            .padding(.leading, CGFloat(depth) * 12)
        }
        .buttonStyle(AgentCardButtonStyle())
    }

    private func swarmSection(_ swarm: AgentSwarmState) -> some View {
        inspectorSection(String(localized: "Swarm")) {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(verbatim: swarm.title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(MactermTheme.fg)
                        Spacer(minLength: 4)
                        Text("\(swarm.activeMemberCount)/\(swarm.members.count) active")
                            .font(.terminal(size: 10))
                            .foregroundStyle(MactermTheme.accent)
                    }
                    if !swarm.goal.isEmpty {
                        Text(verbatim: swarm.goal)
                            .font(.system(size: 11))
                            .foregroundStyle(MactermTheme.fgMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .inspectorCard()

                if !swarm.threads.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Threads")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(MactermTheme.fgMuted)
                        ForEach(swarm.threads) { thread in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: thread.title)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(MactermTheme.fg)
                                if !thread.goal.isEmpty {
                                    Text(verbatim: thread.goal)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(MactermTheme.fgMuted)
                                        .lineLimit(2)
                                }
                            }
                            .inspectorCard()
                        }
                    }
                }

                if !swarm.boardMessages.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Recent Board Posts")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(MactermTheme.fgMuted)
                        ForEach(swarm.boardMessages.suffix(6).reversed()) { msg in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 5) {
                                    Text(verbatim: "#\(msg.seq)")
                                        .font(.terminal(size: 10))
                                        .foregroundStyle(MactermTheme.fgDim)
                                    Text(verbatim: msg.agent)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(MactermTheme.accent)
                                    Spacer(minLength: 0)
                                    if let ts = msg.timestamp, !ts.isEmpty {
                                        Text(verbatim: ts)
                                            .font(.terminal(size: 9.5))
                                            .foregroundStyle(MactermTheme.fgDim)
                                    }
                                }
                                Text(verbatim: msg.text)
                                    .font(.system(size: 11))
                                    .foregroundStyle(MactermTheme.fgMuted)
                                    .lineLimit(3)
                            }
                            .inspectorCard()
                        }
                    }
                }
            }
        }
    }

    // MARK: - 2. Skills & Slash Commands

    @ViewBuilder
    private var skillsContent: some View {
        if !session.recommendedSkills.isEmpty {
            inspectorSection(String(localized: "Recommended")) {
                VStack(spacing: 6) {
                    ForEach(session.recommendedSkills) { skill in
                        skillRow(skill, highlighted: true)
                    }
                }
            }
        }

        inspectorSection(String(localized: "Skills")) {
            let otherSkills = session.skills.filter { !$0.isRecommended }
            if otherSkills.isEmpty, session.recommendedSkills.isEmpty {
                emptyNote(String(localized: "No skills discovered for this workspace."))
            } else if otherSkills.isEmpty {
                emptyNote(String(localized: "All discovered skills are shown above."))
            } else {
                VStack(spacing: 6) {
                    ForEach(otherSkills) { skill in
                        skillRow(skill, highlighted: false)
                    }
                }
            }
        }

        inspectorSection(String(localized: "Slash Commands")) {
            if session.slashCommands.isEmpty {
                emptyNote(String(localized: "No slash commands advertised by this harness."))
            } else {
                VStack(spacing: 6) {
                    ForEach(session.slashCommands) { command in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: command.name)
                                    .font(.terminal(size: 11.5, weight: .semibold))
                                    .foregroundStyle(MactermTheme.fg)
                                if !command.description.isEmpty {
                                    Text(verbatim: command.description)
                                        .font(.system(size: 11))
                                        .foregroundStyle(MactermTheme.fgMuted)
                                        .lineLimit(2)
                                }
                            }
                            Spacer(minLength: 4)
                            Button("Use") {
                                onUseSlashCommand(command.name)
                            }
                            .buttonStyle(.borderless)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(MactermTheme.accent)
                        }
                        .inspectorCard()
                    }
                }
            }
        }
    }

    private func skillRow(_ skill: AgentSessionSkill, highlighted: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10.5))
                        .foregroundStyle(highlighted ? MactermTheme.accent : MactermTheme.fgMuted)
                    Text(verbatim: skill.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MactermTheme.fg)
                        .lineLimit(1)
                }
                if !skill.description.isEmpty {
                    Text(verbatim: skill.description)
                        .font(.system(size: 11))
                        .foregroundStyle(MactermTheme.fgMuted)
                        .lineLimit(2)
                }
                if let reason = skill.recommendationReason, !reason.isEmpty {
                    Text(verbatim: reason)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(MactermTheme.accent)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Button("Use") {
                onUseSkill(skill.name)
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(MactermTheme.accent)
        }
        .inspectorCard(fill: highlighted ? MactermTheme.accentSoft : nil)
    }

    // MARK: - 3. Changed Files

    private var changesContent: some View {
        inspectorSection(String(localized: "Modified Files")) {
            if session.changedFiles.isEmpty {
                emptyNote(String(localized: "No file edits recorded in this session yet."))
            } else {
                VStack(spacing: 6) {
                    ForEach(session.changedFiles) { change in
                        fileChangeCard(change)
                    }
                }
            }
        }
    }

    private func fileChangeCard(_ change: AgentFileChange) -> some View {
        let isExpanded = expandedDiffPaths.contains(change.path)
        let basename = (change.path as NSString).lastPathComponent
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    if isExpanded {
                        expandedDiffPaths.remove(change.path)
                    } else {
                        expandedDiffPaths.insert(change.path)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: change.latestDiff == nil ? "doc.text" : (isExpanded ? "chevron.down" : "chevron.right"))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(MactermTheme.fgMuted)
                            .frame(width: 12)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: basename)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(MactermTheme.fg)
                                .lineLimit(1)
                            Text(verbatim: change.path)
                                .font(.terminal(size: 10))
                                .foregroundStyle(MactermTheme.fgDim)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    }
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    if change.additions > 0 {
                        Text(verbatim: "+\(change.additions)")
                            .font(.terminal(size: 10.5, weight: .semibold))
                            .foregroundStyle(MactermTheme.success)
                    }
                    if change.deletions > 0 {
                        Text(verbatim: "-\(change.deletions)")
                            .font(.terminal(size: 10.5, weight: .semibold))
                            .foregroundStyle(MactermTheme.failure)
                    }
                }

                Button {
                    onOpenFile(change.path, nil)
                } label: {
                    Image(systemName: "arrow.up.forward.square")
                        .font(.system(size: 11))
                        .foregroundStyle(MactermTheme.fgMuted)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Open file"))
            }

            if isExpanded, let diff = change.latestDiff, !diff.isEmpty {
                ScrollView(.horizontal) {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(
                            Array(diff.split(separator: "\n", omittingEmptySubsequences: false).prefix(40).enumerated()),
                            id: \.offset
                        ) { _, line in
                            let str = String(line)
                            Text(verbatim: str)
                                .font(.terminal(size: 10.5))
                                .foregroundStyle(diffLineColor(str))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(8)
                }
                .background(MactermTheme.bg.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
        .inspectorCard()
    }

    private func diffLineColor(_ line: String) -> Color {
        if line.hasPrefix("+"), !line.hasPrefix("+++") {
            return MactermTheme.success
        }
        if line.hasPrefix("-"), !line.hasPrefix("---") {
            return MactermTheme.failure
        }
        if line.hasPrefix("@@") {
            return MactermTheme.accent
        }
        return MactermTheme.fgMuted
    }

    // MARK: - 4. Session Details & Quick Actions

    @ViewBuilder
    private var sessionContent: some View {
        inspectorSection(String(localized: "Connection")) {
            VStack(alignment: .leading, spacing: 7) {
                metadataRow(String(localized: "Harness"), value: session.harnessKind.displayName)
                metadataRow(String(localized: "Mode"), value: AgentDesignTokens.localizedConnectionMode(session.mode))
                metadataRow(String(localized: "Status"), value: AgentDesignTokens.localizedRunState(session.runState))
                if let model = session.modelName, !model.isEmpty {
                    metadataRow(String(localized: "Model"), value: model, monospace: true)
                }
                if let effort = session.reasoningEffort {
                    metadataRow(String(localized: "Reasoning"), value: AgentDesignTokens.localizedEffort(effort))
                }
                metadataRow(String(localized: "Approvals"), value: AgentDesignTokens.localizedApprovalPolicy(session.approvalPolicy))
            }
            .inspectorCard()
        }

        if !session.totalTokenUsage.isEmpty {
            inspectorSection(String(localized: "Usage")) {
                VStack(alignment: .leading, spacing: 7) {
                    metadataRow(
                        String(localized: "Input"),
                        value: AgentDesignTokens.formatTokenCount(session.totalTokenUsage.inputTokens),
                        monospace: true
                    )
                    metadataRow(
                        String(localized: "Output"),
                        value: AgentDesignTokens.formatTokenCount(session.totalTokenUsage.outputTokens),
                        monospace: true
                    )
                    if session.totalTokenUsage.cachedInputTokens > 0 {
                        metadataRow(
                            String(localized: "Cached"),
                            value: AgentDesignTokens.formatTokenCount(session.totalTokenUsage.cachedInputTokens),
                            monospace: true
                        )
                    }
                    if let cost = session.totalTokenUsage.costUSD {
                        metadataRow(
                            String(localized: "Cost"),
                            value: String(format: "$%.4f", cost),
                            monospace: true
                        )
                    }
                }
                .inspectorCard()
            }
        }

        if session.externalSessionID != nil || session.transcriptPath != nil {
            inspectorSection(String(localized: "Identifiers")) {
                VStack(alignment: .leading, spacing: 8) {
                    if let extID = session.externalSessionID, !extID.isEmpty {
                        HStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Session ID")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(MactermTheme.fgDim)
                                Text(verbatim: extID)
                                    .font(.terminal(size: 10.5))
                                    .foregroundStyle(MactermTheme.fg)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 4)
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(extID, forType: .string)
                                copiedSessionID = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                                    copiedSessionID = false
                                }
                            } label: {
                                Image(systemName: copiedSessionID ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 11))
                                    .foregroundStyle(copiedSessionID ? MactermTheme.success : MactermTheme.fgMuted)
                            }
                            .buttonStyle(.plain)
                            .help(String(localized: "Copy session ID"))
                        }
                    }

                    if let path = session.transcriptPath, !path.isEmpty {
                        HStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Transcript")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(MactermTheme.fgDim)
                                Text(verbatim: path)
                                    .font(.terminal(size: 10))
                                    .foregroundStyle(MactermTheme.fgMuted)
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 4)
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                            } label: {
                                Image(systemName: "folder")
                                    .font(.system(size: 11))
                                    .foregroundStyle(MactermTheme.fgMuted)
                            }
                            .buttonStyle(.plain)
                            .help(String(localized: "Reveal transcript in Finder"))
                        }
                    }
                }
                .inspectorCard()
            }
        }

        inspectorSection(String(localized: "Quick Actions")) {
            VStack(spacing: 6) {
                quickActionButton(String(localized: "Copy Markdown Transcript"), systemImage: "doc.on.clipboard", action: onCopyMarkdown)
                quickActionButton(String(localized: "Refresh Skills & Commands"), systemImage: "arrow.clockwise", action: onRefreshSkills)
                quickActionButton(String(localized: "Open Raw Terminal"), systemImage: "terminal", action: onOpenRawPTY)
                quickActionButton(
                    String(localized: "Peek Raw Terminal"),
                    systemImage: "rectangle.bottomhalf.filled",
                    action: onTogglePeekPTY
                )
            }
        }
    }

    // MARK: - Helpers

    private func inspectorSection(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(verbatim: title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MactermTheme.fgMuted)
            content()
        }
    }

    private func emptyNote(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 12))
            .foregroundStyle(MactermTheme.fgDim)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6)
    }

    private func metadataRow(_ label: String, value: String, monospace: Bool = false) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: label)
                .font(.system(size: 11.5))
                .foregroundStyle(MactermTheme.fgMuted)
            Spacer(minLength: 8)
            Text(verbatim: value)
                .font(monospace ? .terminal(size: 11) : .system(size: 11.5, weight: .medium))
                .foregroundStyle(MactermTheme.fg)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func quickActionButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 11.5))
                    .foregroundStyle(MactermTheme.fgMuted)
                    .frame(width: 16)
                Text(verbatim: title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MactermTheme.fg)
                Spacer(minLength: 0)
            }
            .inspectorCard()
        }
        .buttonStyle(AgentCardButtonStyle())
    }

    @ViewBuilder
    private func subagentStatusGlyph(_ status: AgentSubagentStatus) -> some View {
        switch status {
        case .running:
            StatusSpinner(isSpinning: true, controlSize: .mini, isOnAccent: false)
                .frame(width: 10, height: 10)
        case .waiting:
            Circle()
                .fill(MactermTheme.warning)
                .frame(width: 7, height: 7)
        case .done:
            Circle()
                .fill(MactermTheme.success)
                .frame(width: 7, height: 7)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 10))
                .foregroundStyle(MactermTheme.failure)
        }
    }
}

private extension View {
    func inspectorCard(fill: Color? = nil) -> some View {
        padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                fill ?? MactermTheme.surface,
                in: RoundedRectangle(cornerRadius: AgentDesignTokens.inspectorCardCornerRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: AgentDesignTokens.inspectorCardCornerRadius, style: .continuous)
                    .strokeBorder(MactermTheme.border, lineWidth: 1)
            )
    }
}

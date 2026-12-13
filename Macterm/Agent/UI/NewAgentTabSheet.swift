import SwiftUI

/// Native launcher sheet (`⌘⇧N`) for opening a dedicated Rich Agent Canvas tab
/// powered by Codex, Claude Code, Antigravity, or any Custom ACP CLI.
struct NewAgentTabSheet: View {
    @Environment(AppState.self)
    private var appState
    @Environment(ProjectStore.self)
    private var projectStore
    @Environment(WindowState.self)
    private var windowState
    @Environment(\.dismiss)
    private var dismiss

    enum HarnessChoice: String, CaseIterable, Identifiable {
        case codex
        case claude
        case antigravity
        case customACP

        var id: String { rawValue }

        var title: String {
            switch self {
            case .codex: "Codex"
            case .claude: "Claude Code"
            case .antigravity: "Antigravity"
            case .customACP: String(localized: "Custom ACP")
            }
        }

        var subtitle: String {
            switch self {
            case .codex: String(localized: "OpenAI Codex via app-server JSON-RPC")
            case .claude: String(localized: "Anthropic Claude Code via stream-json")
            case .antigravity: String(localized: "Google Antigravity via ACP protocol")
            case .customACP: String(localized: "Any Agent Client Protocol compatible CLI")
            }
        }

        var previewKind: AgentHarnessKind {
            switch self {
            case .codex: .codex
            case .claude: .claude
            case .antigravity: .antigravity
            case .customACP: .acp(name: "Custom ACP", command: [])
            }
        }
    }

    @State
    private var selectedHarness: HarnessChoice = .codex
    @State
    private var customName = ""
    @State
    private var customCommand = "opencode acp"
    @State
    private var approvalPolicy: AgentApprovalPolicy = .onRequest
    @State
    private var initialPrompt = ""

    private var targetProjectID: UUID? {
        windowState.newAgentTabProjectID ?? windowState.activeProjectID ?? appState.activeProjectID
    }

    private var targetProjectName: String {
        guard let id = targetProjectID else { return String(localized: "Scratch Tabs") }
        if let project = projectStore.projects.first(where: { $0.id == id }) {
            return project.name
        }
        return Project.synthetic(for: id)?.name ?? String(localized: "Workspace")
    }

    private var canLaunch: Bool {
        if selectedHarness == .customACP {
            return !parsedCustomCommand.isEmpty
        }
        return true
    }

    private var parsedCustomCommand: [String] {
        customCommand
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(MactermTheme.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text("New Agent Tab")
                        .font(.headline)
                        .foregroundStyle(MactermTheme.fg)
                    Text("Launch in \(targetProjectName)")
                        .font(.caption)
                        .foregroundStyle(MactermTheme.fgMuted)
                }
                Spacer()
            }

            // 2x2 harness selection grid.
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                ForEach(HarnessChoice.allCases) { choice in
                    harnessCard(choice)
                }
            }

            if selectedHarness == .customACP {
                VStack(alignment: .leading, spacing: 8) {
                    TextField(
                        String(localized: "Adapter Name"),
                        text: $customName,
                        prompt: Text(verbatim: "OpenCode")
                    )
                    TextField(
                        String(localized: "ACP Command"),
                        text: $customCommand,
                        prompt: Text(verbatim: "opencode acp")
                    )
                    .font(.terminal(.body))
                }
                .textFieldStyle(.roundedBorder)
            }

            HStack(spacing: 12) {
                Text("Approval Policy")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MactermTheme.fgMuted)
                Spacer()
                Picker(String(localized: "Approval Policy"), selection: $approvalPolicy) {
                    ForEach(AgentApprovalPolicy.allCases) { policy in
                        Text(AgentDesignTokens.localizedApprovalPolicy(policy))
                            .tag(policy)
                    }
                }
                .labelsHidden()
                .frame(width: 150)
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("Initial Prompt (Optional)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MactermTheme.fgMuted)
                TextField(
                    String(localized: "What would you like the agent to work on?"),
                    text: $initialPrompt,
                    axis: .vertical
                )
                .lineLimit(2 ... 4)
                .textFieldStyle(.roundedBorder)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Launch Agent") {
                    launch()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canLaunch)
            }
        }
        .padding(20)
        .frame(width: 440)
        .background(MactermTheme.bg)
        .preferredColorScheme(MactermTheme.colorScheme)
        .onAppear {
            selectedHarness = HarnessChoice(rawValue: Preferences.shared.defaultAgentHarness) ?? .codex
        }
    }

    private func harnessCard(_ choice: HarnessChoice) -> some View {
        let isSelected = selectedHarness == choice
        return Button {
            selectedHarness = choice
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    AgentDesignTokens.harnessIconView(choice.previewKind, size: 15)
                    Text(verbatim: choice.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(MactermTheme.fg)
                    Spacer(minLength: 0)
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(MactermTheme.accent)
                    }
                }
                Text(verbatim: choice.subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(MactermTheme.fgMuted)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, minHeight: 68, alignment: .topLeading)
            .background(
                isSelected ? MactermTheme.accentSoft : MactermTheme.surface,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isSelected ? MactermTheme.accent : MactermTheme.border, lineWidth: isSelected ? 1.5 : 1)
            )
        }
        .buttonStyle(AgentCardButtonStyle())
    }

    private func launch() {
        guard canLaunch else { return }
        Preferences.shared.defaultAgentHarness = selectedHarness.rawValue

        let harnessKind: AgentHarnessKind = switch selectedHarness {
        case .codex: .codex
        case .claude: .claude
        case .antigravity: .antigravity
        case .customACP:
            .acp(
                name: customName.trimmingCharacters(in: .whitespacesAndNewlines),
                command: parsedCustomCommand
            )
        }

        let trimmedPrompt = initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        appState.createAgentTab(
            harnessKind: harnessKind,
            approvalPolicy: approvalPolicy,
            initialPrompt: trimmedPrompt.isEmpty ? nil : trimmedPrompt,
            projectID: targetProjectID,
            projects: projectStore.projects,
            in: windowState
        )
        windowState.newAgentTabProjectID = nil
        dismiss()
    }
}

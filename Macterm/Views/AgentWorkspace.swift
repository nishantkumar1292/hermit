import SwiftUI

enum AgentSection: CaseIterable {
    case changes
    case history
    case inbox

    var title: String {
        switch self {
        case .changes: String(localized: "Changes")
        case .history: String(localized: "History")
        case .inbox: String(localized: "Inbox")
        }
    }
}

struct AgentWorkspace: View {
    let project: Project?
    @Environment(WindowState.self) private var window
    @Environment(AppState.self) private var app

    var body: some View {
        @Bindable var window = window
        let tab = project.flatMap { app.selectedTab(for: $0.id, in: window) }
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if let icon = tab?.focusedPane?.displayAgentIcon {
                    Image(icon.rawValue).resizable().scaledToFit().foregroundStyle(icon.brandColor)
                        .frame(width: 18, height: 18)
                }
                Text(verbatim: tab?.sidebarRowTitle ?? project?.name ?? appDisplayName)
                    .font(.headline).lineLimit(1)
                Spacer(minLength: 0)
                if let project, let tab, let workspace = app.workspaces[project.id] {
                    let related = workspace.tabs.filter { $0.agentTaskID == tab.agentTaskID && $0.id != tab.id }
                    if !related.isEmpty {
                        Menu("Related Agents", systemImage: "point.3.connected.trianglepath.dotted") {
                            ForEach(related) { other in
                                Button(other.sidebarRowTitle) {
                                    app.selectTab(other.id, projectID: project.id, in: window)
                                    app.restoreFocusToActivePane()
                                }
                            }
                        }
                        .menuStyle(.borderlessButton).fixedSize().help("Related Agents")
                    }
                }
                if let tab, AgentHandoff.canStart(in: tab) {
                    Button(AppCommand.continueWithAgent.title, systemImage: "arrow.triangle.swap") {
                        window.agentHandoff = AgentHandoff(tab: tab)
                    }
                    .help(AppCommand.continueWithAgent.title)
                }
                if let project, !Project.isSynthetic(project.id), !ProjectPath.isRemote(project.path) {
                    Button(AppCommand.newAgentTask.title, systemImage: "square.and.pencil") {
                        window.newAgentProject = project
                    }
                    .help(AppCommand.newAgentTask.title)
                }
                Button("Close", systemImage: "xmark") {
                    window.showsAgentWorkspace = false
                    app.restoreFocusToActivePane()
                }
                .help(AppCommand.toggleAgentWorkspace.title)
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless).padding(14)
            Picker("Agent Workspace", selection: $window.agentSection) {
                ForEach(AgentSection.allCases, id: \.self) { section in
                    Text(section.title).tag(section)
                }
            }
            .labelsHidden().pickerStyle(.segmented).padding(.horizontal, 12).padding(.bottom, 12)
            Divider()
            Group {
                switch window.agentSection {
                case .inbox: AgentInbox()
                case .history: AgentHistoryView()
                case .changes:
                    if let tab, let pane = tab.focusedPane {
                        AgentTaskView(pane: pane)
                            .id(pane.id)
                    } else {
                        ContentUnavailableView("Select a Tab", systemImage: "rectangle.split.2x1")
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(MactermTheme.bg)
    }
}

/// Scope a draft to its pane and foreground program. Never write a Return to a terminal.
private struct AgentTaskView: View {
    @Bindable var pane: Pane
    @Environment(AppState.self) private var app
    @State private var showAnswer = false
    @State private var changed = false

    private var directory: String {
        pane.liveForegroundPID.flatMap { ProcessInspector.workingDirectory(pid: $0) } ?? pane.projectPath
    }

    var body: some View {
        VStack(spacing: 0) {
            if pane.isRemote {
                ContentUnavailableView("Open a Local Checkout", systemImage: "folder")
            } else {
                let path = directory
                if let reviewedTurn = pane.reviewTarget?.turn {
                    DisclosureGroup(isExpanded: $showAnswer) {
                        ScrollView {
                            AgentAnswerView(text: reviewedTurn.answer)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 175)
                    } label: {
                        Text(verbatim: reviewedTurn.prompt.isEmpty ? String(localized: "Answer") : reviewedTurn.prompt)
                            .font(.headline).lineLimit(1)
                    }
                    .padding(12)
                    Divider()
                }
                AgentChangesView(directory: path, initialFile: pane.reviewTarget?.file) { feedback in
                    if pane.reviewDraft.isEmpty { pane.reviewPID = pane.liveForegroundPID }
                    pane.reviewDraft += (pane.reviewDraft.isEmpty ? "" : "\n") + feedback
                }
                .id([path, pane.reviewTarget?.file ?? ""])
            }
            if !pane.reviewDraft.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Review feedback", text: $pane.reviewDraft, axis: .vertical)
                        .lineLimit(2 ... 6).textFieldStyle(.roundedBorder)
                    if changed {
                        Text("Check the active agent before you insert feedback.")
                            .foregroundStyle(MactermTheme.warning)
                    }
                    HStack {
                        Button("Clear") {
                            pane.reviewDraft = ""
                            changed = false
                        }
                        Spacer()
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(pane.reviewDraft, forType: .string)
                        }
                        if let agent = ResumableAgentKind(agentIcon: pane.agentIcon) {
                            Button("Insert in \(agent.productName)") { insert(agent) }
                                .disabled(pane.awaitingInput || pane.isReadOnly || pane.isMirror || pane.reviewPID == nil)
                        }
                    }
                }
                .padding(12)
            }
        }
        .onChange(of: pane.liveForegroundPID) {
            pane.reviewTarget = nil
        }
    }

    private func insert(_ agent: ResumableAgentKind) {
        pane.refreshForegroundProcess()
        guard let pid = pane.reviewPID, pane.liveForegroundPID == pid, pane.agentIcon == agent.agentIcon,
              app.focusedPane(for: pane.projectID) === pane,
              !pane.awaitingInput, !pane.isReadOnly, !pane.isMirror,
              let view = pane.nsView, view.window?.isKeyWindow == true,
              !view.passwordInput, !view.detectedPasswordInput
        else {
            changed = true
            return
        }
        if view.isHiddenOrHasHiddenAncestor {
            if !pane.chatDraft.isEmpty { pane.chatDraft += " " }
            pane.chatDraft += AgentFeedback.singleLine(pane.reviewDraft)
        } else if !view.sendText(AgentFeedback.singleLine(pane.reviewDraft)) {
            changed = true
            return
        }
        pane.reviewDraft = ""
        changed = false
        app.restoreFocusToActivePane()
    }
}

enum AgentFeedback {
    static func singleLine(_ text: String) -> String {
        text.components(separatedBy: .controlCharacters.union(.newlines))
            .filter { !$0.isEmpty }.joined(separator: " ")
    }
}

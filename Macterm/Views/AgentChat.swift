import SwiftUI

struct AgentChat: View {
    static let columnWidth: CGFloat = 704

    @Bindable var pane: Pane
    let tab: TerminalTab
    let pid: pid_t
    let transcript: AgentHistory.Transcript
    let focused: Bool
    let onFocus: () -> Void
    @Environment(AppState.self) private var app
    @Environment(WindowState.self) private var window
    @FocusState private var composing: Bool
    @State private var checkTerminal = false
    @State private var pending: String?

    private var agent: ResumableAgentKind { transcript.source.kind }
    private var shell: Pane? { pane.agentShellID.flatMap { tab.splitRoot.findPane(id: $0) } }

    var body: some View {
        VStack(spacing: 0) {
            if !pane.taskSteps.isEmpty {
                DisclosureGroup("Task instructions") {
                    ScrollView {
                        ForEach(pane.taskSteps) { step in
                            Text(verbatim: step.title).font(.headline)
                            Text(verbatim: step.text).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .frame(maxHeight: 200)
                }
                .padding(.horizontal, 18).padding(.bottom, 10)
            }
            AgentTranscriptView(transcript: transcript, pane: pane, title: tab.customTitle ?? pane.displayTitle, onContinue: { turn in
                onFocus()
                window.agentHandoff = AgentHandoff(tab: tab, excerpt: turn)
            }, onFile: { file, turn in
                onFocus()
                pane.reviewTarget = (file, turn)
                window.showAgentSection(.changes)
            }, controls: {
                controls.labelStyle(.iconOnly)
            })
            composer
        }
        .background(MactermTheme.bg)
        .task(id: focused) {
            // Let AppKit finish removing the terminal from the key loop before focusing the field.
            await Task.yield()
            if !Task.isCancelled { composing = focused }
        }
        .onChange(of: composing) { if composing, !focused { onFocus() } }
        .onChange(of: pane.chatFocusRequest) { if focused { composing = true } }
        .task(id: pending) {
            guard let pending else { return }
            let source = transcript.source
            let matches = await Self.matches(source, pid: pid, path: pane.projectPath)
            guard !Task.isCancelled else { return }
            self.pending = nil
            guard matches, pending == pane.chatDraft else {
                checkTerminal = true
                return
            }
            submit(pending)
        }
    }

    private var controls: some View {
        HStack(spacing: 18) {
            Button("Agent Terminal", systemImage: "terminal") {
                onFocus()
                pane.agentTerminalPID = pid
            }
            .help("Agent Terminal")
            Button(action: toggleShell) {
                if shell != nil, tab.zoomedPaneID == nil {
                    Label("Hide Shell", systemImage: "rectangle.lefthalf.filled")
                } else {
                    Label("Open Shell", systemImage: "rectangle.split.2x1")
                }
            }
            .help("Toggle the shell beside the chat")
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if checkTerminal {
                Text("Check the prompt in Agent Terminal before you send this message.")
                    .foregroundStyle(MactermTheme.warning)
            }
            VStack(spacing: 14) {
                TextField("Message \(agent.productName)", text: $pane.chatDraft, axis: .vertical)
                    .textFieldStyle(.plain).font(.system(size: 16))
                    .foregroundStyle(MactermTheme.fg)
                    .lineLimit(1 ... 6).focused($composing)
                    .onChange(of: pane.chatDraft) {
                        let line = AgentFeedback.singleLine(pane.chatDraft)
                        if line != pane.chatDraft { pane.chatDraft = line }
                    }
                    .onSubmit(send)
                    .padding(.horizontal, 5).padding(.top, 5)
                HStack(spacing: 10) {
                    Button("Reference Files…", systemImage: "plus", action: addFiles)
                        .font(.system(size: 16)).frame(width: 26, height: 26).help("Reference Files…")
                    Spacer(minLength: 0)
                    Image(agent.agentIcon.rawValue).resizable().scaledToFit().frame(width: 15, height: 15)
                        .foregroundStyle(agent.agentIcon.brandColor).accessibilityHidden(true)
                    Text(verbatim: agent.productName).lineLimit(1)
                    Button("Send", systemImage: "arrow.up.circle.fill", action: send)
                        .font(.system(size: 28)).disabled(!canSend).help("Send")
                }
                .buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(MactermTheme.fg)
            }
            .padding(12)
            .background {
                RoundedRectangle(cornerRadius: 20).fill(MactermTheme.hover)
                    .shadow(color: MactermTheme.fg.opacity(0.08), radius: 12, y: 3)
            }
            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(composing ? MactermTheme.fg.opacity(0.32) : MactermTheme.border))
        }
        .frame(maxWidth: AgentChat.columnWidth).padding(.horizontal, 20).padding(.vertical, 14)
    }

    private func addFiles() {
        guard let window = pane.nsView?.window else { return }
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: pane.projectPath)
        panel.allowsMultipleSelection = true
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, pane.acceptsChatInput(from: transcript.source, pid: pid) else { return }
            for url in panel.urls {
                if !pane.chatDraft.isEmpty { pane.chatDraft += " " }
                pane.chatDraft += AgentFeedback.singleLine(url.path.debugDescription)
            }
            composing = true
        }
    }

    private var canSend: Bool {
        pending == nil && !pane.chatDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !pane.awaitingInput
    }

    private func send() {
        guard canSend else { return }
        pending = pane.chatDraft
    }

    nonisolated private static func matches(_ source: AgentHistory.Source, pid: pid_t, path: String) async -> Bool {
        let directory = ProcessInspector.workingDirectory(pid: pid) ?? path
        return AgentConversation.livePath(kind: source.kind, foregroundPID: pid, directory: directory, includeResume: true) == source.path
    }

    private func submit(_ text: String) {
        pane.refreshForegroundProcess()
        guard !text.isEmpty, text == AgentFeedback.singleLine(text),
              pane.acceptsChatInput(from: transcript.source, pid: pid),
              app.focusedPane(for: pane.projectID) === pane, tab.focusedPane === pane,
              let view = pane.nsView, view.window?.isKeyWindow == true,
              !view.passwordInput, !view.detectedPasswordInput, !view.hasPendingTerminalInput,
              view.sendText(text), view.sendKey(keyCode: 36, mods: [])
        else {
            checkTerminal = true
            return
        }
        pane.chatDraft = ""
        pane.readingPosition = nil
        checkTerminal = false
        composing = true
    }

    private func toggleShell() {
        if let shell {
            if tab.zoomedPaneID == nil {
                tab.toggleZoom(paneID: pane.id)
            } else {
                app.focusPane(shell.id, projectID: pane.projectID)
            }
        } else {
            pane.ensureScrollView().preserveAgentGrid(true)
            pane.agentShellID = app.splitPane(
                pane.id,
                direction: .horizontal,
                projectID: pane.projectID,
                newPaneWorkingDirectory: ProcessInspector.workingDirectory(pid: pid)
            )
        }
        app.restoreFocusToActivePane()
    }
}

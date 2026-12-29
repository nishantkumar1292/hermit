import SwiftUI

struct AgentChat: View {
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
            HStack(spacing: 10) {
                Image(agent.agentIcon.rawValue).resizable().scaledToFit()
                    .foregroundStyle(agent.agentIcon.brandColor).frame(width: 18, height: 18)
                Text(verbatim: agent.productName).font(.headline).lineLimit(1)
                if pane.executionState == .running {
                    ProgressView().controlSize(.small)
                    Text("Working").foregroundStyle(.secondary)
                }
                Spacer()
                ViewThatFits(in: .horizontal) {
                    controls.labelStyle(.titleAndIcon).fixedSize()
                    controls.labelStyle(.iconOnly)
                }
            }
            .buttonStyle(.borderless).padding(.horizontal, 18).padding(.vertical, 12)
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
            AgentTranscriptView(transcript: transcript, pane: pane, onContinue: { turn in
                onFocus()
                window.agentHandoff = AgentHandoff(tab: tab, excerpt: turn)
            }, onFile: { file, turn in
                onFocus()
                pane.reviewTarget = (file, turn)
                window.showAgentSection(.changes)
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
        HStack(spacing: 14) {
            Button("Agent Terminal", systemImage: "text.alignleft") {
                onFocus()
                pane.agentTerminalPID = pid
            }
            .help("Agent Terminal")
            Button(action: toggleShell) {
                if shell != nil, tab.zoomedPaneID == nil {
                    Label("Hide Shell", systemImage: "sidebar.right")
                } else {
                    Label("Open Shell", systemImage: "terminal")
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
            HStack(alignment: .bottom, spacing: 12) {
                TextField("Message \(agent.productName)", text: $pane.chatDraft, axis: .vertical)
                    .textFieldStyle(.plain).font(.system(size: 14))
                    .lineLimit(1 ... 6).focused($composing)
                    .onChange(of: pane.chatDraft) {
                        let line = AgentFeedback.singleLine(pane.chatDraft)
                        if line != pane.chatDraft { pane.chatDraft = line }
                    }
                    .onSubmit(send)
                    .padding(.vertical, 6)
                Button("Send", systemImage: "arrow.up.circle.fill", action: send)
                    .labelStyle(.iconOnly).buttonStyle(.plain).font(.system(size: 26))
                    .foregroundStyle(canSend ? MactermTheme.accent : MactermTheme.fgMuted)
                    .disabled(!canSend).help("Send")
            }
            .padding(12)
            .background(MactermTheme.surface, in: RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(composing ? MactermTheme.accent : MactermTheme.border))
        }
        .frame(maxWidth: 820).padding(18)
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

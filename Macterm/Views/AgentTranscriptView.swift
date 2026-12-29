import SwiftUI

/// The pane keeps its surface attached at full size while the conversation is visible.
struct AgentLiveAnswer<Terminal: View>: View {
    let pane: Pane
    let focused: Bool
    let onFocus: () -> Void
    @ViewBuilder let terminal: (Bool) -> Terminal
    @Environment(WindowState.self) private var window: WindowState?
    @Environment(AppState.self) private var app: AppState?
    @Environment(\.scenePhase) private var phase
    @State private var snapshot: AgentSnapshot?

    private var target: AgentTarget? {
        guard window != nil, !pane.isRemote, !pane.isMirror, let pid = pane.liveForegroundPID,
              let kind = ResumableAgentKind(agentIcon: pane.agentIcon)
        else { return nil }
        return AgentTarget(pid: pid, kind: kind, path: pane.projectPath)
    }

    var body: some View {
        let current = target
        let tab = window.flatMap { app?.selectedTab(for: pane.projectID, in: $0) }
        let transcript = snapshot?.target == current ? snapshot?.transcript : nil
        let available = transcript != nil && tab != nil && !pane.searchState.isVisible && pane.copyModeLabel == nil
            && !pane.awaitingInput && !pane.isReadOnly
        let chat = available && pane.agentTerminalPID != current?.pid
        VStack(spacing: 0) {
            if available, !chat {
                HStack {
                    Button("Back to Chat", systemImage: "chevron.left") {
                        onFocus()
                        pane.agentTerminalPID = nil
                    }
                    Spacer()
                }
                .buttonStyle(.borderless).padding(10)
            }
            terminal(chat)
                .opacity(chat ? 0 : 1)
                .allowsHitTesting(!chat)
                .accessibilityHidden(chat)
                .overlay {
                    if chat, let current, let transcript, let tab {
                        AgentChat(pane: pane, tab: tab, pid: current.pid, transcript: transcript, focused: focused, onFocus: onFocus)
                            .id(transcript.source)
                    }
                }
        }
        .onChange(of: current) {
            snapshot = nil
            pane.agentTerminalPID = nil
            pane.reviewTarget = nil
        }
        .task(id: phase == .active ? current : nil) {
            guard phase == .active, let current else { return }
            while !Task.isCancelled {
                let next = await AgentSnapshot.read(current, previous: snapshot)
                guard !Task.isCancelled, current == target else { return }
                if next?.stamp != snapshot?.stamp || next?.target != snapshot?.target {
                    if let source = next?.transcript?.source { pane.bindChat(to: source) }
                    snapshot = next
                }
                do {
                    try await Task.sleep(for: .milliseconds(pane.executionState == .running ? 1100 : 2800))
                } catch { return }
            }
        }
    }
}

private struct AgentTarget: Equatable {
    let pid: pid_t
    let kind: ResumableAgentKind
    let path: String
}

private struct AgentSnapshot {
    struct Stamp: Equatable {
        let source: AgentHistory.Source
        let modified: Date?
        let size: UInt64?
    }

    let target: AgentTarget
    let stamp: Stamp
    let transcript: AgentHistory.Transcript?
}

private extension AgentSnapshot {
    static func read(_ target: AgentTarget, previous: AgentSnapshot?) async -> AgentSnapshot? {
        let directory = ProcessInspector.workingDirectory(pid: target.pid) ?? target.path
        guard let path = AgentConversation.livePath(
            kind: target.kind,
            foregroundPID: target.pid,
            directory: directory,
            includeResume: true
        ),
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        else { return nil }
        let source = AgentHistory.Source(kind: target.kind, path: path)
        let stamp = AgentSnapshot.Stamp(
            source: source,
            modified: attributes[.modificationDate] as? Date,
            size: attributes[.size] as? UInt64
        )
        if target == previous?.target, stamp == previous?.stamp { return previous }
        return AgentSnapshot(target: target, stamp: stamp, transcript: AgentHistory.load(source))
    }
}

struct AgentTranscriptView: View {
    let transcript: AgentHistory.Transcript
    var start: Int?
    var pane: Pane?
    var onContinue: ((String) -> Void)?
    var onFile: ((String, AgentHistory.Turn) -> Void)?
    @State private var savedSelection: Int?
    private var selected: Int? {
        get {
            guard let pane else { return savedSelection }
            return pane.readingPosition?.source == transcript.source ? pane.readingPosition?.turn : nil
        }
        nonmutating set {
            if let pane {
                pane.readingPosition = newValue.map { (transcript.source, $0) }
            } else {
                savedSelection = newValue
            }
        }
    }

    @State private var copied = false

    var body: some View {
        let turns = transcript.turns
        let index = (selected ?? start).flatMap { id in turns.firstIndex { $0.id == id } } ?? (turns.count - 1)
        if turns.indices.contains(index) {
            let turn = turns[index]
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Menu {
                        ForEach(Array(turns.enumerated().reversed()), id: \.element.id) { offset, item in
                            Button {
                                selected = item.id
                            } label: {
                                Text(verbatim: "\(offset + 1)   " + String((item.prompt.isEmpty ? item.answer : item.prompt).prefix(65)))
                            }
                        }
                    } label: {
                        Text("Turn \(index + 1) of \(turns.count)")
                            .monospacedDigit()
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                    Spacer()
                    Group {
                        Button("Previous Turn", systemImage: "chevron.left") { selected = turns[index - 1].id }
                            .help("Previous Turn").disabled(index == 0)
                        Button("Next Turn", systemImage: "chevron.right") { selected = turns[index + 1].id }
                            .help("Next Turn").disabled(index + 1 == turns.count)
                        if start == nil {
                            Button("Follow Latest", systemImage: selected == nil ? "arrow.down.circle.fill" : "arrow.down.circle") {
                                selected = nil
                            }
                            .help("Follow Latest")
                        }
                        Button("Copy Answer", systemImage: copied ? "checkmark" : "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            copied = NSPasteboard.general.setString(turn.answer, forType: .string)
                        }
                        .help("Copy Answer").disabled(turn.answer.isEmpty)
                        .task(id: copied) {
                            guard copied else { return }
                            try? await Task.sleep(for: .seconds(2))
                            copied = false
                        }
                    }
                    .buttonStyle(.borderless).labelStyle(.iconOnly)
                }
                .padding(.horizontal, 16).padding(.vertical, 11)
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            if start == nil, selected == nil {
                                ForEach(turns.prefix(index).suffix(2)) { earlier in
                                    messages(earlier)
                                    Divider().padding(.vertical, 12)
                                }
                            }
                            if transcript.partial, index < 3 {
                                Text("Earlier messages are outside the preview.").font(.caption).foregroundStyle(.secondary)
                            }
                            messages(turn) { block in proxy.scrollTo(block, anchor: .top) }
                            if let onContinue, !turn.answer.isEmpty {
                                Button("Continue from This Turn…", systemImage: "arrow.triangle.swap") {
                                    onContinue("User\n\(turn.prompt)\n\n\(transcript.source.kind.productName)\n\(turn.answer)")
                                }
                                .buttonStyle(.link)
                            }
                            if let onFile, !turn.files.isEmpty {
                                Divider()
                                Text("Edit Targets").font(.headline)
                                ForEach(turn.files, id: \.self) { file in
                                    Button { onFile(file, turn) } label: {
                                        Label {
                                            Text(verbatim: file).lineLimit(1).truncationMode(.middle)
                                        } icon: {
                                            Image(systemName: "doc.text")
                                        }
                                    }
                                    .buttonStyle(.link).help(file)
                                }
                            }
                        }
                        .frame(maxWidth: 820, alignment: .leading)
                        .padding(.horizontal, 18).padding(.vertical, 24)
                        .frame(maxWidth: .infinity)
                    }
                    .defaultScrollAnchor(start == nil && selected == nil ? .bottom : .top)
                }
                .id(turn.id)
            }
        }
    }

    @ViewBuilder
    private func messages(_ turn: AgentHistory.Turn, scrollTo: ((Int) -> Void)? = nil) -> some View {
        if !turn.prompt.isEmpty {
            Text(verbatim: turn.prompt)
                .font(.system(size: 14)).lineSpacing(3).textSelection(.enabled)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(MactermTheme.surface, in: RoundedRectangle(cornerRadius: 16))
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        if !turn.tools.isEmpty {
            DisclosureGroup("Tool calls (\(turn.tools.count))") {
                Text(verbatim: turn.tools.joined(separator: "  ·  "))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.callout).foregroundStyle(.secondary)
        }
        if turn.answer.isEmpty {
            Text("No reply saved for this turn.").foregroundStyle(.secondary)
        } else {
            AgentAnswerView(text: turn.answer, scrollTo: scrollTo)
        }
    }
}

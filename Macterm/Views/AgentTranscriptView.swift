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
            // The terminal can keep a wider grid than its split. Lay out chat in the pane's bounds.
            GeometryReader { bounds in
                terminal(chat)
                    .opacity(chat ? 0 : 1)
                    .allowsHitTesting(!chat)
                    .accessibilityHidden(chat)
                if chat, let current, let transcript, let tab {
                    AgentChat(pane: pane, tab: tab, pid: current.pid, transcript: transcript, focused: focused, onFocus: onFocus)
                        .id(transcript.source)
                        .frame(width: bounds.size.width, height: bounds.size.height)
                        .clipped()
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

struct AgentTranscriptView<Controls: View>: View {
    let transcript: AgentHistory.Transcript
    var start: Int?
    var pane: Pane?
    var title: String?
    var onContinue: ((String) -> Void)?
    var onFile: ((String, AgentHistory.Turn) -> Void)?
    @ViewBuilder let controls: () -> Controls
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
            let following = start == nil && selected == nil
            let visible = following ? transcript.recentTurns : turns[index ... index]
            VStack(spacing: 0) {
                toolbar(index, turn)
                ScrollViewReader { proxy in
                    GeometryReader { size in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 22) {
                                if transcript.partial, visible.startIndex == 0 {
                                    Text("Earlier messages are outside the preview.").font(.callout).foregroundStyle(MactermTheme.fgMuted)
                                }
                                ForEach(visible.dropLast()) { item in
                                    messages(item, scrollTo: nil)
                                }
                                messages(turn) { block in
                                    proxy.scrollTo("block-\(block)", anchor: .top)
                                }
                                if let onFile, !turn.files.isEmpty {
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
                            .frame(minWidth: 0, maxWidth: AgentChat.columnWidth, alignment: .leading)
                            .padding(.horizontal, 20).padding(.vertical, 24)
                            .frame(maxWidth: .infinity, minHeight: size.size.height, alignment: .top)
                        }
                        .defaultScrollAnchor(following ? .bottom : .top)
                        .frame(width: size.size.width, height: size.size.height)
                    }
                }
                .id("\(turn.id)-\(following)")
            }
        }
    }

    private func toolbar(_ index: Int, _ turn: AgentHistory.Turn) -> some View {
        let agent = transcript.source.kind
        let turns = transcript.turns
        return HStack(spacing: 18) {
            Menu {
                Button("Previous Turn", systemImage: "chevron.left") { selected = turns[index - 1].id }
                    .disabled(index == 0)
                Button("Next Turn", systemImage: "chevron.right") { selected = turns[index + 1].id }
                    .disabled(index + 1 == turns.count)
                if start == nil {
                    Button("Follow Latest", systemImage: "arrow.down.circle") { selected = nil }
                }
                if let onContinue, !turn.answer.isEmpty {
                    Button("Continue from This Turn…", systemImage: "arrow.triangle.swap") {
                        let role = turn.isTask ? "Task" : "User"
                        onContinue("\(role)\n\(turn.prompt)\n\n\(agent.productName)\n\(turn.answer)")
                    }
                }
                Divider()
                ForEach(Array(turns.enumerated().reversed()), id: \.element.id) { offset, item in
                    Button {
                        selected = item.id
                    } label: {
                        Text(verbatim: "\(offset + 1)   " + String((item.prompt.isEmpty ? item.answer : item.prompt).prefix(65)))
                    }
                }
            } label: {
                if let title, selected == nil {
                    Text(verbatim: title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                } else {
                    Text("Turn \(index + 1) of \(turns.count)").monospacedDigit()
                }
            }
            .menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true)
            .help("Turn \(index + 1) of \(turns.count)")
            Spacer(minLength: 0)
            if pane?.executionState == .running, turns.last?.durationMS == nil {
                ProgressView().controlSize(.small).accessibilityLabel("Working").help("Working")
            }
            if start == nil, selected != nil {
                Button("Follow Latest", systemImage: "arrow.down.circle") { selected = nil }
                    .labelStyle(.iconOnly).help("Follow Latest")
            }
            Button("Copy Answer", systemImage: copied ? "checkmark" : "doc.on.doc") {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(turn.answer, forType: .string)
            }
            .labelStyle(.iconOnly).help("Copy Answer").disabled(turn.answer.isEmpty)
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(2))
                copied = false
            }
            controls()
        }
        .buttonStyle(.plain)
        .foregroundStyle(MactermTheme.fg)
        .padding(.horizontal, 18).padding(.vertical, 12)
    }

    private func messages(_ turn: AgentHistory.Turn, scrollTo: ((Int) -> Void)?) -> some View {
        let steps = turn.displaySteps
        return VStack(alignment: .leading, spacing: turn.isTask ? 9 : 21) {
            if turn.isTask {
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Image(systemName: "waveform.path.ecg").accessibilityHidden(true)
                    Text(verbatim: turn.prompt).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if let date = turn.finishedAt {
                        Text(date, style: .time).monospacedDigit().fixedSize()
                    }
                }
                .foregroundStyle(MactermTheme.fgMuted)
            } else if !turn.prompt.isEmpty {
                Text(verbatim: turn.prompt)
                    .font(.system(size: 15)).lineSpacing(5).foregroundStyle(MactermTheme.fg)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16).padding(.vertical, 11)
                    .background(MactermTheme.hover, in: RoundedRectangle(cornerRadius: 21))
                    .frame(maxWidth: AgentChat.columnWidth * 0.7, alignment: .trailing)
                    .frame(maxWidth: .infinity, alignment: .trailing).padding(.vertical, 10)
            }
            ForEach(steps.indices, id: \.self) { index in
                let step = steps[index]
                if !step.text.isEmpty {
                    AgentAnswerView(text: step.text, scrollTo: index == steps.indices.last ? scrollTo : nil)
                }
                if !step.tools.isEmpty {
                    AgentActivity(tools: step.tools)
                }
            }
            if pane == nil, turn.answer.isEmpty {
                Text("No reply saved for this turn.").foregroundStyle(MactermTheme.fgMuted)
            }
            if let recap = turn.recap {
                Label {
                    Text(verbatim: recap).font(.system(size: 14)).lineSpacing(4).textSelection(.enabled)
                } icon: {
                    Image(systemName: "text.alignleft").accessibilityLabel("Recap")
                }
                .foregroundStyle(MactermTheme.fgMuted).padding(.top, 6)
            }
        }
    }
}

private struct AgentActivity: View {
    let tools: [String]
    @State private var expanded = false

    @ViewBuilder private var summary: some View {
        if tools.allSatisfy({ ["Bash", "exec_command", "run_command"].contains($0) }) {
            Label("Commands (\(tools.count))", systemImage: "terminal")
        } else if tools.allSatisfy({ ["Read", "view_file"].contains($0) }) {
            Label("File reads (\(tools.count))", systemImage: "book")
        } else if tools.allSatisfy({ ["Edit", "MultiEdit", "Write", "apply_patch", "edit_file", "write_file"].contains($0) }) {
            Label("Edit requests (\(tools.count))", systemImage: "pencil")
        } else {
            Label("Tool calls (\(tools.count))", systemImage: "wrench.and.screwdriver")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 8) {
                    summary
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption2)
                }
            }
            .buttonStyle(.plain)
            if expanded {
                Text(verbatim: tools.joined(separator: "  ·  ")).font(.terminal(size: 13))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(size: 14)).foregroundStyle(MactermTheme.fgMuted)
    }
}

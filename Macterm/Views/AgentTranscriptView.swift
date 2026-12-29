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
            // The terminal grid can exceed the pane. Size both views from the pane and keep live
            // messages outside GeometryReader, which can defer an update until a resize.
            Color.clear.overlay(alignment: .topLeading) {
                terminal(chat)
                    .opacity(chat ? 0 : 1)
                    .allowsHitTesting(!chat)
                    .accessibilityHidden(chat)
            }
            .overlay {
                if chat, let current, let transcript, let tab {
                    AgentChat(
                        pane: pane,
                        tab: tab,
                        pid: current.pid,
                        transcript: transcript,
                        focused: focused,
                        onFocus: onFocus,
                        lastUpdate: snapshot?.stamp.modified
                    )
                    .id(transcript.source)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    .clipped()
                }
            }
        }
        .onChange(of: current) {
            snapshot = nil
            pane.agentTerminalPID = nil
            pane.reviewTarget = nil
        }
        .task(id: current.map { AgentWatch(target: $0, source: snapshot?.stamp.source, phase: phase) }) {
            guard let current else { return }
            let path = snapshot?.target == current ? snapshot?.stamp.source.path : nil
            let interval: Duration? = phase == .background ? nil : .milliseconds(path == nil ? 1100 : 2800)
            await AgentTranscriptUpdates.observe(path: path, poll: interval) {
                let next = await AgentSnapshot.read(current, previous: snapshot)
                guard !Task.isCancelled, current == target else { return }
                if next?.stamp != snapshot?.stamp || next?.target != snapshot?.target {
                    if let source = next?.transcript?.source { pane.bindChat(to: source) }
                    snapshot = next
                }
            }
        }
    }
}

private struct AgentWatch: Equatable {
    let target: AgentTarget
    let source: AgentHistory.Source?
    let phase: ScenePhase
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
    var lastUpdate: Date?
    var showTerminal: (() -> Void)?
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

    private var handoffTitle: String? {
        AgentRunFeedback.handoffTitle(for: transcript, step: pane?.taskSteps.last, path: pane?.env?["HERMIT_HANDOFF"])
    }

    @State private var copied = false
    @State private var textSize: CGFloat = 17
    @State private var answer = AgentAnswer.empty
    @State private var viewport = CGSize.zero

    var body: some View {
        ScrollViewReader { proxy in
            conversation(width: viewport.width, proxy: proxy)
        }
    }

    @ViewBuilder
    private func conversation(width: CGFloat, proxy: ScrollViewProxy) -> some View {
        let turns = transcript.turns
        let index = (selected ?? start).flatMap { id in turns.firstIndex { $0.id == id } } ?? (turns.count - 1)
        if turns.indices.contains(index) {
            let turn = turns[index]
            let following = start == nil && selected == nil
            let visible = following ? transcript.recentTurns : turns[index ... index]
            let latest = turn.steps.last?.text ?? ""
            let parsedAnswer = answer
            let sections = latest.hasPrefix(parsedAnswer.source) ? parsedAnswer.sections : []
            let margin = (width - AgentChat.columnWidth) / 2
            let showOutline = margin >= 236 && sections.count > 1
            VStack(spacing: 0) {
                toolbar(index, turn, sections: showOutline ? [] : sections, proxy: proxy)
                if let pane, !pane.taskSteps.isEmpty {
                    instructions(pane.taskSteps)
                }
                Color.clear.overlay(alignment: .topLeading) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            ForEach(visible.dropLast()) { item in
                                messages(item)
                            }
                            messages(turn, current: parsedAnswer, live: following)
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
                        .frame(maxWidth: .infinity, minHeight: viewport.height, alignment: .top)
                    }
                    .defaultScrollAnchor(following ? .bottom : .top)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .id("\(turn.id)-\(following)")
                    if showOutline {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 14) {
                                Text("Contents").font(.headline).foregroundStyle(MactermTheme.fg)
                                sectionLinks(sections, proxy: proxy)
                            }
                            .buttonStyle(.plain).font(.system(size: 13))
                            .foregroundStyle(MactermTheme.fgMuted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 16)
                            .overlay(alignment: .leading) { MactermTheme.border.frame(width: 1) }
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .frame(width: min(220, margin - 64))
                        .padding(.top, 26)
                        .offset(x: width - margin + 40)
                    }
                }
                .onGeometryChange(for: CGSize.self) { $0.size } action: { viewport = $0 }
            }
            .task(id: latest) {
                let parsed = await AgentAnswer.read(latest)
                if !Task.isCancelled { answer = parsed }
            }
        }
    }

    private func instructions(_ steps: [AgentTaskStep]) -> some View {
        DisclosureGroup {
            ScrollView {
                ForEach(steps) { step in
                    Text(verbatim: step.title).font(.headline)
                    Text(verbatim: step.text).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxHeight: 200)
        } label: {
            HStack {
                if let handoffTitle {
                    Text(verbatim: handoffTitle).font(.headline)
                    Spacer()
                }
                Text("Task instructions").foregroundStyle(MactermTheme.fgMuted)
            }
        }
        .frame(maxWidth: AgentChat.columnWidth)
        .padding(.horizontal, 20).padding(.top, 14)
    }

    private func prompt(_ turn: AgentHistory.Turn) -> String {
        if turn.id == transcript.turns.first?.id, let handoffTitle { return handoffTitle }
        return turn.prompt
    }

    private func sectionLinks(_ sections: [AgentAnswerBlock.Section], proxy: ScrollViewProxy) -> some View {
        ForEach(sections) { entry in
            Button {
                proxy.scrollTo("block-\(entry.id)", anchor: .top)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let symbol = entry.symbol { Image(systemName: symbol) }
                    Text(verbatim: entry.title).multilineTextAlignment(.leading).lineLimit(2)
                }
            }
            .help(entry.title)
        }
    }

    private func toolbar(
        _ index: Int,
        _ turn: AgentHistory.Turn,
        sections: [AgentAnswerBlock.Section],
        proxy: ScrollViewProxy
    ) -> some View {
        let agent = transcript.source.kind
        let turns = transcript.turns
        return HStack(spacing: 16) {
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
                if transcript.partial { Text("Earlier messages are outside the preview.") }
                ForEach(Array(turns.enumerated().reversed()), id: \.element.id) { offset, item in
                    Button {
                        selected = item.id
                    } label: {
                        Text(verbatim: "\(offset + 1)   " + String((item.prompt.isEmpty ? item.answer : prompt(item)).prefix(65)))
                    }
                }
            } label: {
                if let title, selected == nil {
                    Text(verbatim: title).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                } else {
                    Text("Turn \(index + 1) of \(turns.count)").monospacedDigit()
                }
            }
            .menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true)
            .help("Turn \(index + 1) of \(turns.count)")
            Spacer(minLength: 0)
            if selected != nil, pane?.executionState == .running, turns.last?.durationMS == nil {
                ProgressView().controlSize(.small).accessibilityLabel("Working").help("Working")
            }
            if start == nil, selected != nil {
                Button("Follow Latest", systemImage: "arrow.down.circle") { selected = nil }
                    .labelStyle(.iconOnly).help("Follow Latest")
            }
            if sections.count > 1 {
                Menu("Contents", systemImage: "list.bullet") { sectionLinks(sections, proxy: proxy) }
                    .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Contents")
            }
            Menu("Text Size", systemImage: "textformat.size") {
                Picker("Text Size", selection: $textSize) {
                    ForEach([15, 17, 19, 21], id: \.self) { size in
                        Text("\(size) pt").tag(CGFloat(size))
                    }
                }
                .pickerStyle(.inline)
            }
            .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Text Size")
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
        .frame(minWidth: 0, maxWidth: AgentChat.columnWidth)
        .padding(.vertical, 14)
        .overlay(alignment: .bottom) { Divider() }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
    }

    private func messages(_ turn: AgentHistory.Turn, current: AgentAnswer? = nil, live: Bool = false) -> some View {
        let steps = turn.displaySteps
        let status = live ? pane.flatMap {
            AgentRunFeedback.status(for: turn, execution: $0.executionState, failed: $0.completionFailed || $0.chatRunFailed)
        } : nil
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
            } else if !turn.prompt.isEmpty, turn.id != transcript.turns.first?.id || handoffTitle == nil {
                Text(verbatim: turn.prompt)
                    .font(.system(size: textSize - 1)).lineSpacing(5).foregroundStyle(MactermTheme.fg)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16).padding(.vertical, 11)
                    .background(MactermTheme.surface, in: RoundedRectangle(cornerRadius: 18))
                    .frame(maxWidth: AgentChat.columnWidth * 0.7, alignment: .trailing)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            if steps.count > 1 {
                AgentProgress(steps: steps.dropLast(), size: textSize, expanded: start != nil)
            }
            if let latest = steps.last {
                if !latest.text.isEmpty {
                    AgentAnswerView(text: latest.text, size: textSize, current: current)
                        .id(turn.steps.count)
                }
                if !latest.tools.isEmpty, status == nil {
                    AgentActivity(tools: latest.tools)
                }
            }
            if let status, let showTerminal {
                AgentRunRow(status: status, agent: transcript.source.kind, turn: turn, lastUpdate: lastUpdate, showTerminal: showTerminal)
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

private struct AgentRunRow: View {
    let status: AgentRunFeedback
    let agent: ResumableAgentKind
    let turn: AgentHistory.Turn
    let lastUpdate: Date?
    let showTerminal: () -> Void

    var body: some View {
        let tools = turn.steps.last?.tools ?? []
        HStack(alignment: .top, spacing: 12) {
            switch status {
            case .working:
                ProgressView().controlSize(.small).accessibilityHidden(true)
            case .failed:
                Image(systemName: "exclamationmark.circle").foregroundStyle(MactermTheme.failure)
            case .noReply:
                Image(systemName: "info.circle").foregroundStyle(MactermTheme.fgMuted)
            }
            VStack(alignment: .leading, spacing: 10) {
                Group {
                    switch status {
                    case .working: Text("\(agent.productName) is working")
                    case .failed: Text("\(agent.productName) reported an error")
                    case .noReply: Text("No reply recorded yet")
                    }
                }
                .font(.system(size: 16, weight: .medium))
                if let tool = tools.last {
                    detail(tool).font(.system(size: 15)).fixedSize(horizontal: false, vertical: true)
                    AgentActivity(tools: tools)
                } else if status == .working, turn.steps.isEmpty {
                    Text("Waiting for the first update.").foregroundStyle(MactermTheme.fgMuted)
                }
                HStack(spacing: 12) {
                    if let lastUpdate {
                        Text("Last update \(lastUpdate, style: .relative) ago").foregroundStyle(MactermTheme.fgMuted)
                    }
                    Button("Agent Terminal", systemImage: "terminal", action: showTerminal)
                        .buttonStyle(.plain).fixedSize()
                }
                .font(.system(size: 13))
            }
        }
        .foregroundStyle(MactermTheme.fg)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detail(_ tool: String) -> Text {
        if let label = turn.toolDetail { return Text(verbatim: label) }
        switch tool {
        case "read_file",
             "view_file",
             "Read": return Text("File read requested")
        case "run_command",
             "exec_command",
             "Bash": return Text("Command requested")
        default: return Text("Latest tool: \(tool)")
        }
    }
}

private struct AgentProgress: View {
    let steps: ArraySlice<AgentHistory.Turn.Step>
    let size: CGFloat
    @State var expanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 8) {
                    Label("Activity", systemImage: "clock.arrow.circlepath")
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption2)
                }
                .font(.system(size: 14))
                .foregroundStyle(MactermTheme.fgMuted)
            }
            .buttonStyle(.plain)
            if expanded {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(steps.indices, id: \.self) { index in
                        let step = steps[index]
                        if !step.text.isEmpty {
                            AgentAnswerView(text: step.text, size: size - 1)
                        }
                        AgentActivity(tools: step.tools)
                    }
                }
                .padding(.leading, 16)
                .overlay(alignment: .leading) { MactermTheme.border.frame(width: 1) }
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
        } else if tools.allSatisfy({ ["Read", "view_file", "read_file"].contains($0) }) {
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

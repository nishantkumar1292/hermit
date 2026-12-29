import SwiftUI

struct AgentLiveAnswer: View {
    let pane: Pane
    let directory: String
    let onContinue: (String) -> Void
    let onFile: (String, AgentHistory.Turn) -> Void
    @State private var transcript: AgentHistory.Transcript?
    @State private var loading = true
    @State private var refresh = 0
    @Environment(\.scenePhase) private var phase

    private struct Target: Equatable {
        let pid: pid_t?
        let kind: ResumableAgentKind?
        let directory: String
        let revision: Int
        let active: Bool
    }

    var body: some View {
        let target = Target(
            pid: pane.liveForegroundPID,
            kind: ResumableAgentKind(agentIcon: pane.agentIcon),
            directory: directory,
            revision: refresh,
            active: phase == .active
        )
        Group {
            if let transcript {
                AgentTranscriptView(transcript: transcript, pane: pane, onContinue: onContinue, onFile: onFile)
                    .id(transcript.source)
            } else if loading {
                ProgressView().controlSize(.small)
            } else {
                ContentUnavailableView {
                    Label("Live Terminal", systemImage: "terminal")
                } description: {
                    Text("No matching local conversation. Use the terminal or search saved messages.")
                } actions: {
                    Button("Refresh") { refresh += 1 }
                }
            }
        }
        .task(id: target) {
            guard target.active else { return }
            transcript = nil
            guard let kind = target.kind, let pid = target.pid, !pane.isRemote, !pane.isMirror else {
                loading = false
                return
            }
            loading = true
            var previous: Snapshot?
            while !Task.isCancelled {
                let next = await Self.read(kind: kind, pid: pid, directory: target.directory, previous: previous)
                guard !Task.isCancelled, pane.liveForegroundPID == pid else { return }
                if next?.stamp != previous?.stamp { transcript = next?.transcript }
                previous = next
                loading = false
                do {
                    try await Task.sleep(for: .milliseconds(pane.executionState == .running ? 1100 : 2800))
                } catch { return }
            }
        }
    }

    private struct Snapshot {
        struct Stamp: Equatable {
            let source: AgentHistory.Source
            let modified: Date?
            let size: UInt64?
        }

        let stamp: Stamp
        let transcript: AgentHistory.Transcript?
    }

    /// Recheck identity even when the filename and timestamp have not changed.
    nonisolated private static func read(
        kind: ResumableAgentKind, pid: pid_t, directory: String, previous: Snapshot?
    ) async -> Snapshot? {
        guard let path = AgentConversation.livePath(kind: kind, foregroundPID: pid, directory: directory, includeResume: true),
              let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        else { return nil }
        let source = AgentHistory.Source(kind: kind, path: path)
        let stamp = Snapshot.Stamp(source: source, modified: attributes[.modificationDate] as? Date, size: attributes[.size] as? UInt64)
        if stamp == previous?.stamp { return previous }
        return Snapshot(stamp: stamp, transcript: AgentHistory.load(source))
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
                            if transcript.partial {
                                Text("Earlier messages are outside the preview.").font(.caption).foregroundStyle(.secondary)
                            }
                            if !turn.prompt.isEmpty {
                                Text(verbatim: turn.prompt)
                                    .font(.body.weight(.medium)).lineSpacing(2).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(12).background(MactermTheme.surface, in: RoundedRectangle(cornerRadius: 10))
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
                                AgentAnswerView(text: turn.answer) { index in
                                    proxy.scrollTo(index, anchor: .top)
                                }
                            }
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
                        .frame(maxWidth: .infinity, alignment: .leading).padding(18)
                    }
                }
                .id(turn.id)
            }
        }
    }
}

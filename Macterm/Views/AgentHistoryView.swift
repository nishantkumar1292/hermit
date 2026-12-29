import SwiftUI

struct AgentHistoryView: View {
    @State private var text = ""
    @State private var kind: ResumableAgentKind?
    @State private var matches: [AgentHistory.Match] = []
    @State private var selected: AgentHistory.Match?
    @State private var saved: AgentHistory.Transcript?
    @State private var loading = false
    @State private var failed = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let selected {
                HStack {
                    Button("Results", systemImage: "chevron.left") {
                        saved = nil
                        self.selected = nil
                    }
                    .buttonStyle(.borderless)
                    Spacer()
                    Text(verbatim: selected.source.kind.productName)
                    Text("Saved").foregroundStyle(.secondary)
                }
                .padding(14)
                Divider()
                if let saved {
                    AgentTranscriptView(transcript: saved, start: selected.turnID) { EmptyView() }
                } else if failed {
                    ContentUnavailableView("This turn is no longer available.", systemImage: "doc.questionmark")
                } else {
                    ProgressView().controlSize(.small).frame(maxHeight: .infinity)
                }
            } else {
                search
            }
        }
        .task(id: selected) {
            guard let selected else { return }
            let value = await Self.open(selected)
            guard !Task.isCancelled else { return }
            saved = value
            failed = value == nil
        }
    }

    private struct Query: Equatable {
        let text: String
        let kind: ResumableAgentKind?
    }

    private var search: some View {
        let query = Query(text: text.trimmingCharacters(in: .whitespacesAndNewlines), kind: kind)
        return VStack(spacing: 10) {
            HStack {
                TextField("Search saved messages", text: $text)
                    .textFieldStyle(.roundedBorder).focused($focused)
                    .onSubmit { if let first = matches.first { select(first) } }
                Picker("Agent", selection: $kind) {
                    Text("All Agents").tag(nil as ResumableAgentKind?)
                    ForEach(ResumableAgentKind.allCases, id: \.self) { agent in
                        Text(verbatim: agent.productName).tag(Optional(agent))
                    }
                }
                .labelsHidden().fixedSize()
            }
            .padding(.horizontal, 12).padding(.top, 12)
            if query.text.unicodeScalars.count > 128 {
                Text("Use up to 128 characters.").foregroundStyle(.secondary)
                Spacer()
            } else if loading {
                ProgressView().controlSize(.small).frame(maxHeight: .infinity)
            } else if query.text.isEmpty {
                ContentUnavailableView {
                    Label("Search Agent History", systemImage: "text.magnifyingglass")
                } description: {
                    Text("Search the last 1 MB of each of your 100 most recent local conversations. Results stay on this Mac.")
                }
            } else if matches.isEmpty {
                ContentUnavailableView.search(text: query.text)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(matches) { match in
                            Button { select(match) } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text(verbatim: match.source.kind.productName).foregroundStyle(MactermTheme.accent)
                                        Text(verbatim: match.project).lineLimit(1)
                                        Spacer()
                                        Text(match.date, style: .date)
                                    }
                                    .font(.caption)
                                    Text(verbatim: match.title).font(.headline).lineLimit(1)
                                    if match.snippet != match.title {
                                        Text(verbatim: match.snippet).lineLimit(3).foregroundStyle(.secondary)
                                    }
                                }
                                .padding(14).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Divider()
                        }
                    }
                }
            }
        }
        .onAppear { focused = true }
        .task(id: query) {
            matches = []
            loading = !query.text.isEmpty
            guard loading else { return }
            do { try await Task.sleep(for: .milliseconds(280)) } catch { return }
            let found = await Self.find(query)
            guard !Task.isCancelled else { return }
            matches = found
            loading = false
        }
    }

    private func select(_ match: AgentHistory.Match) {
        failed = false
        selected = match
    }

    nonisolated private static func find(_ query: Query) async -> [AgentHistory.Match] {
        AgentHistory.search(query: query.text, kinds: query.kind.map { [$0] } ?? Set(ResumableAgentKind.allCases))
    }

    nonisolated private static func open(_ match: AgentHistory.Match) async -> AgentHistory.Transcript? {
        guard let transcript = AgentHistory.load(match.source),
              transcript.turns.contains(where: { $0.id == match.turnID })
        else { return nil }
        return transcript
    }
}

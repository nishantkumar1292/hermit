import SwiftUI

struct AgentToolsSheet: View {
    typealias Agent = ResumableAgentKind

    @Environment(\.dismiss) private var dismiss
    @State private var review: AgentTools.Review?
    @State private var selected: [String: Agent] = [:]
    @State private var saving = false
    @State private var result: String?
    @State private var automatic = Preferences.shared.agentToolNames != nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Share Agent Tools").font(.title2.weight(.semibold))
            Text("Link skills and copy missing MCP settings for Antigravity, Claude Code, and Codex. These changes apply in all projects.")
                .fixedSize(horizontal: false, vertical: true)
            if let review {
                if !review.unreadable.isEmpty {
                    Text("Cannot read the MCP settings for \(names(review.unreadable)).")
                        .foregroundStyle(MactermTheme.failure)
                }
                List {
                    section("MCP Servers", items: review.items.filter { !$0.isSkill })
                    section("Skills", items: review.items.filter(\.isSkill))
                }
                .listStyle(.inset)
                .overlay {
                    if review.items.isEmpty {
                        ContentUnavailableView("No User Tools Found", systemImage: "wrench.and.screwdriver")
                    }
                }
                .border(.separator)
                .frame(minHeight: 175, idealHeight: 320)

                Toggle("Automatically share new skills and basic HTTPS servers", isOn: $automatic)
                    .disabled(!review.unreadable.isEmpty && !automatic)
                Text("Check new names when the app becomes active or you open a handoff. Review commands and private settings yourself.")
                    .foregroundStyle(.secondary)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                if review.items.contains(where: { $0.needsReview && selected[$0.id] != nil }) {
                    Label(
                        "Other agents can run selected commands. Their config files can contain copies of your credentials.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .fixedSize(horizontal: false, vertical: true)
                }
                if let result {
                    Text(result).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("Refresh") {
                        Task { await refresh() }
                    }
                    Spacer()
                    if saving { ProgressView().controlSize(.small) }
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Apply") {
                        Task { await apply(review) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selected.isEmpty && automatic == (Preferences.shared.agentToolNames != nil))
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 320)
            }
        }
        .padding(20)
        .frame(minWidth: 500, idealWidth: 580, maxWidth: 840, maxHeight: 780)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .task { await refresh() }
    }

    @ViewBuilder
    private func section(_ title: LocalizedStringKey, items: [AgentTools.Item]) -> some View {
        if !items.isEmpty {
            Section(title) {
                ForEach(items) { item in
                    HStack(spacing: 10) {
                        if item.canShare, !item.conflict {
                            Toggle(isOn: Binding(
                                get: { selected[item.id] != nil },
                                set: { selected[item.id] = $0 ? item.sources.first : nil }
                            )) { Text(verbatim: item.name) }
                                .labelsHidden()
                                .toggleStyle(.checkbox)
                        } else {
                            Image(systemName: item.targets.isEmpty && !item.conflict && item.disabled.isEmpty && item.unsupported.isEmpty
                                ? "checkmark.circle" : "exclamationmark.circle")
                                .foregroundStyle(.secondary)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: item.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            details(item).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if item.canShare, item.conflict {
                            Picker("Use settings from", selection: $selected[item.id]) {
                                Text("Skip").tag(Agent?.none)
                                ForEach(item.sources, id: \.self) { source in
                                    Text(verbatim: source.productName).tag(Optional(source))
                                }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
        }
    }

    @ViewBuilder
    private func details(_ item: AgentTools.Item) -> some View {
        if item.canShare {
            let sources = selected[item.id].map { [$0] } ?? item.sources
            Text(verbatim: "\(names(sources)) → \(names(item.targets))")
            if item.needsReview {
                Text("May include commands or credentials")
            }
        } else if item.disabled.isEmpty, item.unsupported.isEmpty, !item.conflict {
            Text("Configured in all three agents")
        }
        if item.conflict {
            Text("Different definitions in \(names(item.sources))")
        }
        if !item.disabled.isEmpty {
            Text("Disabled in \(names(item.disabled))")
        }
        if !item.unsupported.isEmpty {
            Text("Cannot share settings for \(names(item.unsupported))")
        }
    }

    private func names(_ agents: [Agent]) -> String {
        agents.map(\.productName).formatted(.list(type: .and))
    }

    private func refresh() async {
        saving = true
        let updated = await AgentTools.shared.review()
        review = updated
        selected = updated.suggested
        result = nil
        saving = false
    }

    private func apply(_ review: AgentTools.Review) async {
        saving = true
        do {
            try await AgentTools.shared.share(selected, from: review)
            let prior = Set(Preferences.shared.agentToolNames ?? [])
            Preferences.shared.agentToolNames = automatic ? prior.union(review.items.map(\.id)).sorted() : nil
            await refresh()
            selected.removeAll()
            result =
                String(
                    localized: "Settings saved. Restart open agents to load the tools. Check /mcp in each agent and sign in if necessary."
                )
        } catch {
            await refresh()
            result = String(localized: "Some tools could not be shared. Check the updated list and your file permissions.")
        }
    }
}

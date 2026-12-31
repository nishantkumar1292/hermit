import SwiftUI

/// How long a run takes, in at most two units: `<1m`, `41m`, `1h 8m`.
enum RunDuration {
    static func text(from start: Date, to end: Date, locale: Locale = .autoupdatingCurrent) -> String {
        let style = Duration.UnitsFormatStyle
            .units(allowed: [.days, .hours, .minutes], width: .narrow, maximumUnitCount: 2)
            .locale(locale)
        let minutes = (end.timeIntervalSince(start) / 60).rounded(.down)
        guard minutes >= 1 else { return "<" + Duration.seconds(60).formatted(style) }
        return Duration.seconds(minutes * 60).formatted(style)
    }
}

/// Counts use the live tab status. The delay for the elapsed time must
/// never hide a request or count a completed run.
struct SidebarActivity {
    struct Group: Identifiable {
        let project: Project
        let tabs: [TerminalTab]
        var id: UUID { project.id }
    }

    private(set) var running: [Group] = []
    private(set) var runningCount = 0
    private(set) var needsYouCount = 0

    @MainActor
    init(projects: [Project], workspaces: [UUID: Workspace]) {
        for project in [PinnedTabs.project] + projects + [ScratchTabs.project] {
            guard let workspace = workspaces[project.id] else { continue }
            var tabs: [TerminalTab] = []
            for tab in workspace.tabs {
                switch tab.status {
                case .needsYou: needsYouCount += 1
                case .running: tabs.append(tab)
                default: break
                }
            }
            if !tabs.isEmpty {
                running.append(Group(project: project, tabs: tabs))
                runningCount += tabs.count
            }
        }
    }
}

/// Keep both controls above the outline. A change in activity must not
/// move the project rows under the pointer.
struct RunningSection: View {
    let onOpen: (SidebarItem) -> Void
    @Environment(AppState.self) private var app
    @Environment(WindowState.self) private var window
    @Environment(ProjectStore.self) private var projects
    @AppStorage(Preferences.Keys.showTabStatusIndicator)
    private var showTabStatusIndicator: Bool

    var body: some View {
        if showTabStatusIndicator {
            let activity = SidebarActivity(projects: projects.projects, workspaces: app.workspaces)
            HStack(spacing: 6) {
                Button {
                    window.showAgentSection(.inbox)
                } label: {
                    counter(.needsYou, count: activity.needsYouCount)
                }
                .buttonStyle(.plain)
                .help(AppCommand.agentInbox.title)
                Menu {
                    ForEach(activity.running) { group in
                        Section {
                            ForEach(group.tabs) { tab in
                                Button {
                                    onOpen(.tab(projectID: group.id, tabID: tab.id))
                                } label: {
                                    Text(verbatim: tab.titleUnderProject(group.project.name))
                                }
                            }
                        } header: {
                            Text(verbatim: group.project.name)
                        }
                    }
                } label: {
                    counter(.running, count: activity.runningCount)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .disabled(activity.runningCount == 0)
                .help("Show running tabs by project")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
    }

    private func counter(_ status: TabStatus, count: Int) -> some View {
        let label = status.label ?? ""
        return HStack(spacing: 4) {
            Image(systemName: status.sidebarSymbol)
                .foregroundStyle(count > 0 ? status.sidebarColor : .secondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    Text(label)
                    Text(verbatim: count.formatted())
                }.fixedSize()
                Text(verbatim: count.formatted()).fixedSize()
            }
        }
        .font(.subheadline.weight(.semibold).monospacedDigit())
        .frame(maxWidth: .infinity, minHeight: 30)
        .background(
            count > 0 ? status.sidebarColor.opacity(0.13) : MactermTheme.hover,
            in: RoundedRectangle(cornerRadius: 8)
        )
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(count.formatted())
    }
}

extension TabStatus {
    var sidebarSymbol: String {
        switch self {
        case .needsYou: "questionmark.bubble.fill"
        case .running: "play.circle.fill"
        case .failed: "xmark.circle.fill"
        case .done: "checkmark.circle.fill"
        case .waiting: "clock"
        case .idle: "circle"
        }
    }

    @MainActor
    var sidebarColor: Color {
        switch self {
        case .needsYou: MactermTheme.warning
        case .running: MactermTheme.accent
        case .failed: MactermTheme.failure
        case .done: MactermTheme.success
        case .waiting,
             .idle: .secondary
        }
    }
}

/// Use the same shapes in project counts, agent captions, and shell rows.
/// Keep the symbol visible when the selection has an accent background.
struct SidebarStatusSymbol: View {
    let status: TabStatus
    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var arrivals = 0

    var body: some View {
        Image(systemName: status.sidebarSymbol)
            .foregroundStyle(prominence == .increased ? .primary : status.sidebarColor)
            .symbolEffect(.bounce, value: arrivals)
            .onChange(of: status) { _, new in
                if new == .needsYou, !reduceMotion { arrivals += 1 }
            }
            .accessibilityHidden(true)
    }
}

struct AgentStatusLine: View {
    let tab: TerminalTab
    @Environment(AppState.self) private var app

    var body: some View {
        let status = tab.status
        let request = tab.splitRoot.allPanes().first(where: \.awaitingInput)?.inputRequests.first
        let label = request?.label ?? status.label ?? String(localized: "Idle")
        HStack(spacing: 4) {
            HStack(spacing: 4) {
                SidebarStatusSymbol(status: status)
                ViewThatFits(in: .horizontal) {
                    if let kind = request?.kind, kind != .unknown {
                        HStack(spacing: 4) {
                            Text(status.label ?? "")
                            Text(verbatim: "·").accessibilityHidden(true)
                            Text(label)
                        }.fixedSize()
                    }
                    Text(label).fixedSize()
                    Color.clear.frame(width: 0, height: 0)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .fontWeight(status == .needsYou ? .semibold : .medium)
            .padding(.horizontal, status == .needsYou ? 5 : 0)
            .padding(.vertical, 1)
            .background(MactermTheme.warning.opacity(status == .needsYou ? 0.16 : 0), in: Capsule())
            .layoutPriority(1)
            Spacer(minLength: 0)
            if status == .running, let entry = app.runningTabs.entries.first(where: { $0.id == tab.id }) {
                TimelineView(.periodic(from: entry.since, by: 60)) { context in
                    ViewThatFits(in: .horizontal) {
                        Text(verbatim: RunDuration.text(from: entry.since, to: context.date))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .fixedSize()
                        Color.clear.frame(width: 0, height: 0)
                    }
                }
            }
        }
        .lineLimit(1)
        .font(.caption)
        .foregroundStyle(status == .idle ? .secondary : .primary)
        .help(request?.detail ?? label)
        .accessibilityElement(children: .combine)
    }
}

import SwiftUI

/// The sizes of the Running section, and the pure rules over them.
enum RunningSectionMetrics {
    /// One row: two lines of text and its padding. Every row has this height
    /// in every state, so a status change moves nothing.
    static let rowHeight: CGFloat = 36
    static let headerHeight: CGFloat = 24
    /// The hairline below the rows and the space around it.
    static let footerHeight: CGFloat = 9
    /// The most of the sidebar that the section takes.
    static let maximumShare: CGFloat = 0.5

    /// The height of the rows. Past the share, the rows scroll, and the last
    /// one that shows is cut in half: that says that there are more.
    static func rowsHeight(count: Int, sidebarHeight: CGFloat) -> CGFloat {
        let full = CGFloat(count) * rowHeight
        let available = sidebarHeight * maximumShare - headerHeight - footerHeight
        guard full > available else { return full }
        let whole = (available / rowHeight - 0.5).rounded(.down)
        return min(full, (max(1, whole) + 0.5) * rowHeight)
    }
}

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

/// The section at the top of the sidebar that shows every tab that runs, from
/// every project, the pinned tabs and the scratch tabs. `RunningTabs` decides
/// which tabs those are. It takes no space while nothing runs.
///
/// It is above the `List`, not in it. The rows of the List scroll away, and
/// `SidebarOutlineSelectionSync` counts them. The section is not a second
/// `List` either, because that sync looks for the one outline view of the
/// sidebar.
///
/// Nothing in it moves while a tab runs. A row says that its tab runs by being
/// here, and the run time is the only thing that changes.
struct RunningSection<RowMenu: View>: View {
    /// The height of the sidebar, for the share that the rows can take.
    let sidebarHeight: CGFloat
    /// The tab that this window shows.
    let activeItem: SidebarItem?
    let onOpen: (SidebarItem) -> Void
    @ViewBuilder
    let rowMenu: (SidebarItem) -> RowMenu

    @Environment(AppState.self)
    private var appState
    @Environment(ProjectStore.self)
    private var projectStore
    @AppStorage(Preferences.Keys.showTabStatusIndicator)
    private var showTabStatusIndicator: Bool

    private struct Row: Identifiable {
        let entry: RunningTabs.Entry
        let tab: TerminalTab
        /// 1-based, as in the project's own list.
        let index: Int
        let project: Project

        var id: UUID { entry.tabID }
        var item: SidebarItem { .tab(projectID: project.id, tabID: tab.id) }
    }

    private var rows: [Row] {
        guard showTabStatusIndicator else { return [] }
        return appState.runningTabs.entries.compactMap { entry in
            guard let project = Project.synthetic(for: entry.projectID)
                ?? projectStore.projects.first(where: { $0.id == entry.projectID }),
                let tabs = appState.workspaces[entry.projectID]?.tabs,
                let index = tabs.firstIndex(where: { $0.id == entry.tabID })
            else { return nil }
            return Row(entry: entry, tab: tabs[index], index: index + 1, project: project)
        }
    }

    var body: some View {
        let rows = rows
        if !rows.isEmpty {
            VStack(spacing: 0) {
                RunningSectionHeader(
                    runningCount: rows.count(where: { $0.entry.status == .running }),
                    needsYouCount: rows.count(where: { $0.entry.status == .needsYou })
                )
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(rows) { row in
                            RunningSectionRow(
                                entry: row.entry,
                                tab: row.tab,
                                index: row.index,
                                project: row.project,
                                isActive: row.item == activeItem,
                                onOpen: { onOpen(row.item) }
                            )
                            .contextMenu { rowMenu(row.item) }
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: RunningSectionMetrics.rowsHeight(count: rows.count, sidebarHeight: sidebarHeight))
                Divider()
                    .padding(.horizontal, 8)
                    .frame(height: RunningSectionMetrics.footerHeight)
            }
            .padding(.horizontal, 10)
        }
    }
}

/// "Running 4", and the number of tabs that wait for the user. The number
/// counts the rows that are scrolled out of view too.
private struct RunningSectionHeader: View {
    let runningCount: Int
    let needsYouCount: Int
    @Environment(WindowState.self) private var window

    var body: some View {
        HStack(spacing: 4) {
            Text("Running")
                .fontWeight(.semibold)
            // No "0" while the last rows show how they ended.
            Text(verbatim: runningCount > 0 ? runningCount.formatted() : "")
                .monospacedDigit()
            Spacer(minLength: 0)
            Button {
                window.showAgentSection(.inbox)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "questionmark.bubble.fill")
                        .foregroundStyle(MactermTheme.warning)
                    Text(verbatim: needsYouCount.formatted())
                        .monospacedDigit()
                }
            }
            .buttonStyle(.plain)
            .disabled(needsYouCount == 0)
            .help(AppCommand.agentInbox.title)
            .opacity(needsYouCount > 0 ? 1 : 0)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(TabStatus.needsYou.label ?? "")
            .accessibilityValue(needsYouCount.formatted())
            .accessibilityHidden(needsYouCount == 0)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .frame(height: RunningSectionMetrics.headerHeight)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isHeader)
    }
}

/// One tab that runs. The title has the whole first line, because it is what
/// the user looks for. The second line has the project and, at the end, the run
/// time. A tab that stopped to ask, or that ended, shows its status in words
/// there.
///
/// The status is read from the entry, not from the tab: a row outlives the run
/// by a few seconds (`RunningTabs.exitDelay`) to show how it ended.
private struct RunningSectionRow: View {
    let entry: RunningTabs.Entry
    let tab: TerminalTab
    let index: Int
    let project: Project
    let isActive: Bool
    let onOpen: () -> Void
    @State
    private var isHovered = false

    private var iconOverride: String? {
        switch project.id {
        case PinnedTabs.projectID: "pin"
        case ScratchTabs.projectID: ScratchTabs.iconSymbol
        default: nil
        }
    }

    /// The title without the project name that Codex adds to it. The second
    /// line shows the project.
    private var title: String {
        let title = tab.sidebarRowTitle
        let suffix = " | \(project.name)"
        return title.hasSuffix(suffix) ? String(title.dropLast(suffix.count)) : title
    }

    private var request: AgentRequest? {
        tab.splitRoot.allPanes().first(where: \.awaitingInput)?.inputRequests.first
    }

    private var background: Color {
        if isActive { return MactermTheme.fg.opacity(0.14) }
        if entry.status == .needsYou { return MactermTheme.warning.opacity(0.14) }
        return isHovered ? MactermTheme.hover : .clear
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 7) {
                TabGlyph(
                    tab: tab,
                    index: index,
                    symbolOverride: iconOverride,
                    tint: project.color.map { MactermTheme.color(for: $0) }
                )
                .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: project.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        if entry.status == .running {
                            runTime
                        } else {
                            statusLabel
                        }
                    }
                    .font(.caption)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 8)
            .frame(height: RunningSectionMetrics.rowHeight)
            .background(background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(RowHoverTracker(isHovered: $isHovered))
        .help(request?.detail ?? title)
        .accessibilityValue(entry.status.label ?? "")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    /// Text that changes one time each minute, from the start of the run.
    private var runTime: some View {
        TimelineView(.periodic(from: entry.since, by: 60)) { context in
            Text(verbatim: RunDuration.text(from: entry.since, to: context.date))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .fixedSize()
    }

    /// Needs You, Failed or Done, as a word and a shape.
    private var statusLabel: some View {
        HStack(spacing: 3) {
            Text(entry.status == .needsYou ? request?.label ?? entry.status.label ?? "" : entry.status.label ?? "")
                .fontWeight(entry.status == .needsYou ? .semibold : .regular)
            if let symbol = entry.status.runningSectionSymbol {
                Image(systemName: symbol)
                    .foregroundStyle(entry.status.runningSectionColor)
            }
        }
        .fixedSize()
        .accessibilityHidden(true)
    }
}

private extension TabStatus {
    /// The shapes of `TabStatusAccessory`, at the size of the caption line.
    var runningSectionSymbol: String? {
        switch self {
        case .needsYou: "questionmark.bubble.fill"
        case .failed: "xmark.circle.fill"
        case .done: "checkmark.circle.fill"
        case .idle,
             .running: nil
        }
    }

    @MainActor
    var runningSectionColor: Color {
        switch self {
        case .needsYou: MactermTheme.warning
        case .failed: MactermTheme.failure
        case .done: MactermTheme.success
        case .idle,
             .running: .clear
        }
    }
}

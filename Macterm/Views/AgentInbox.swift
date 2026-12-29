import SwiftUI

struct AgentInbox: View {
    @Environment(WindowState.self) private var window
    @Environment(AppState.self) private var app
    @Environment(ProjectStore.self) private var projects

    private struct Waiting: Identifiable {
        let project: Project
        let tab: TerminalTab
        let pane: Pane
        var id: UUID { pane.id }
    }

    private var waiting: [Waiting] {
        let ids = [PinnedTabs.projectID, ScratchTabs.projectID] + projects.projects.map(\.id)
        var rows: [Waiting] = []
        for id in ids {
            guard let project = Project.synthetic(for: id) ?? projects.projects.first(where: { $0.id == id }),
                  let workspace = app.workspaces[id]
            else { continue }
            for tab in workspace.tabs {
                for pane in tab.splitRoot.allPanes() where pane.awaitingInput {
                    rows.append(Waiting(project: project, tab: tab, pane: pane))
                }
            }
        }
        return rows
    }

    var body: some View {
        let rows = waiting
        if rows.isEmpty {
            ContentUnavailableView("No Pending Requests", systemImage: "tray")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        Button {
                            guard row.pane.awaitingInput else { return }
                            app.selectProject(row.project.id, in: window)
                            app.selectTab(row.tab.id, projectID: row.project.id, in: window)
                            app.focusPane(row.id, projectID: row.project.id)
                            app.restoreFocusToActivePane()
                        } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                HStack {
                                    Text(verbatim: row.tab.customTitle ?? row.pane.sidebarSegmentTitle)
                                        .font(.headline).lineLimit(1)
                                    Spacer()
                                    Image(systemName: "arrow.up.left").foregroundStyle(.secondary)
                                }
                                Text(verbatim: row.project.name).font(.caption).foregroundStyle(.secondary)
                                ForEach(Array(row.pane.inputRequests.enumerated()), id: \.offset) { _, request in
                                    Label(request.label, systemImage: "questionmark.bubble.fill")
                                        .font(.callout.weight(.medium)).foregroundStyle(MactermTheme.warning)
                                    if let detail = request.detail {
                                        Text(verbatim: detail).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                            .background(isSelected(row) ? MactermTheme.accentSoft : .clear)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Open the request in the terminal")
                        Divider()
                    }
                    Text("Select a request to answer it in the terminal.")
                        .font(.callout).foregroundStyle(.secondary).padding(16)
                }
            }
        }
    }

    private func isSelected(_ row: Waiting) -> Bool {
        window.activeProjectID == row.project.id
            && app.selectedTab(for: row.project.id, in: window)?.focusedPaneID == row.id
    }
}

import Foundation
@testable import Macterm
import Testing

struct RunningSectionTests {
    private static let runTimes: [Int: String] = [
        0: "<1m",
        59: "<1m",
        60: "1m",
        2519: "41m",
        4080: "1h 8m",
        7200: "2h",
        90000: "1d 1h",
    ]

    @Test(arguments: runTimes)
    func the_run_time_has_at_most_two_units(seconds: Int, expected: String) {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let text = RunDuration.text(
            from: start,
            to: start.addingTimeInterval(TimeInterval(seconds)),
            locale: Locale(identifier: "en_US")
        )
        #expect(text == expected)
    }

    @MainActor
    @Test
    func only_an_automatic_codex_title_omits_the_project_suffix() throws {
        let tab = TerminalTab(projectPath: "/work", projectID: UUID())
        let pane = try #require(tab.focusedPane)
        pane.receiveReportedTitle("Review | work", programPID: 42)
        pane.applyForegroundRefresh(name: "codex", foregroundPID: 42)
        try #require(tab.agentIcon == .codex)
        #expect(tab.titleUnderProject("work") == "Review")
        #expect(tab.titleUnderProject("other") == "Review | work")
        #expect(tab.titleUnderProject(nil) == "Review | work")
        tab.customTitle = "My review | work"
        #expect(tab.titleUnderProject("work") == "My review | work")
    }

    @MainActor
    @Test
    func activity_follows_project_order_and_counts_each_tab_once() throws {
        let projects = [Project(name: "B", path: "/b"), Project(name: "A", path: "/a")]
        let all = [PinnedTabs.project] + projects + [ScratchTabs.project]
        let spaces = Dictionary(uniqueKeysWithValues: all.map {
            ($0.id, Workspace(projectID: $0.id, projectPath: $0.path))
        })
        for space in spaces.values {
            space.activeTab?.focusedPane?.applyProgramStatus([.init(state: .working)])
        }
        let pane = try #require(spaces[projects[0].id]?.activeTab?.focusedPane)
        pane.applyProgramStatus([.init(state: .blocked, kind: .permission), .init(state: .working)])
        let activity = SidebarActivity(projects: projects, workspaces: spaces)
        #expect(activity.needsYouCount == 1)
        #expect(activity.runningCount == 3)
        #expect(activity.running.map(\.id) == [PinnedTabs.projectID, projects[1].id, ScratchTabs.projectID])

        pane.applyProgramStatus([.init(state: .working)])
        let resumed = SidebarActivity(projects: projects, workspaces: spaces)
        #expect(resumed.needsYouCount == 0)
        #expect(resumed.running.map(\.id) == all.map(\.id))
        pane.applyProgramStatus([.init(state: .done)])
        #expect(SidebarActivity(projects: projects, workspaces: spaces).runningCount == 3)
    }
}

import SwiftUI

struct NewAgentTaskSheet: View {
    @State var project: Project
    @State private var title = ""
    @State private var suffix = String(UUID().uuidString.prefix(8)).lowercased()
    @Environment(AppState.self) private var app
    @Environment(ProjectStore.self) private var projects
    @Environment(WindowState.self) private var window
    @Environment(\.dismiss) private var dismiss

    @State private var agent = ResumableAgentKind.claude
    @State private var prompt = ""
    @State private var files: [String] = []
    @State private var isolated = false
    @State private var starting = false
    @State private var problem: String?
    @FocusState private var focused: Bool

    private var task: AgentTaskLaunch {
        AgentTaskLaunch(project: project, agent: agent, prompt: prompt, references: files, isolated: isolated, suffix: suffix)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New Agent Task").font(.title2.weight(.semibold))
            HStack {
                Picker("Project", selection: Binding(get: { project.id }, set: { id in
                    guard let selected = projects.projects.first(where: { $0.id == id }), selected.id != project.id else { return }
                    project = selected
                    files = []
                    isolated = false
                    problem = nil
                })) {
                    ForEach(projects.projects.filter { !$0.isRemote }) { item in
                        Text(verbatim: item.name).tag(item.id)
                    }
                }
                TextField("Task name (optional)", text: $title).textFieldStyle(.roundedBorder)
            }
            Label { Text(verbatim: ProjectPath.homeContracted(task.directory)).lineLimit(1).truncationMode(.middle) } icon: {
                Image(systemName: "folder")
            }
            .foregroundStyle(.secondary)
            Picker("Agent", selection: $agent) {
                ForEach(ResumableAgentKind.allCases, id: \.self) { agent in
                    Text(verbatim: agent.productName).tag(agent)
                }
            }
            .pickerStyle(.segmented)
            TextEditor(text: $prompt)
                .font(.body).focused($focused).accessibilityLabel("Task instructions")
                .frame(minHeight: 115, idealHeight: 155).padding(6)
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(MactermTheme.border))
            if !files.isEmpty {
                ScrollView {
                    VStack(alignment: .leading) {
                        ForEach(files, id: \.self) { path in
                            HStack {
                                Text(verbatim: path).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Button("Remove", systemImage: "xmark.circle") { files.removeAll { $0 == path } }
                                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                            }
                        }
                    }
                }
                .frame(height: min(90, CGFloat(files.count) * 24))
            }
            HStack {
                Button("Reference Files…", systemImage: "paperclip", action: addFiles)
                Spacer()
                if GitWorktrees.gitDir(atRoot: project.path) != nil {
                    Toggle("Use a new Git worktree", isOn: $isolated)
                }
            }
            if isolated {
                Text("Create \(task.branch) at the latest commit. Uncommitted changes stay in the original folder.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("This task shares the project folder with other agents.").font(.callout).foregroundStyle(.secondary)
            }
            if let problem { Text(problem).foregroundStyle(MactermTheme.failure) }
            HStack {
                if starting { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start with \(agent.productName)") {
                    starting = true
                    Task { await start() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22).frame(minWidth: 500, idealWidth: 580, maxWidth: 820, maxHeight: 760)
        .onAppear { focused = true }
        .disabled(starting).interactiveDismissDisabled(starting)
    }

    private func addFiles() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: project.path)
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        problem = nil
        for file in panel.urls {
            if let path = AgentTaskLaunch.reference(file, root: project.path) {
                if !files.contains(path) { files.append(path) }
            } else {
                problem = String(localized: "Select files inside the project folder.")
            }
        }
    }

    private func start() async {
        defer { starting = false }
        let task = self.task
        guard let file = try? AgentHandoffFile.write(task.brief) else {
            problem = String(localized: "Cannot save the task instructions.")
            return
        }
        guard await task.prepare() else {
            _ = unlink(file.path)
            problem = String(localized: "Cannot prepare the task folder at \(task.directory).")
            return
        }
        guard projects.projects.contains(where: { $0.id == project.id && $0.path == project.path }),
              let tabID = app.createTab(
                  projectID: project.id,
                  projects: projects.projects,
                  workingDirectory: task.directory,
                  command: task.command,
                  env: ["HERMIT_HANDOFF": file.path]
              )
        else {
            _ = unlink(file.path)
            problem = String(localized: "The project changed. Check the task folder at \(task.directory).")
            return
        }
        window.expandedProjects.insert(project.id)
        app.selectProject(project.id, in: window)
        app.selectTab(tabID, projectID: project.id, in: window)
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let pane = app.selectedTab(for: project.id, in: window)?.focusedPane {
            pane.taskSteps = [AgentTaskStep(source: nil, target: agent, text: task.brief)]
            if !name.isEmpty { app.setTabTitle(containing: pane.id, projectID: project.id, title: name) }
        }
        window.showsAgentWorkspace = false
        Task.detached {
            try? await Task.sleep(for: .seconds(AgentHandoffFile.lifetime))
            _ = unlink(file.path)
        }
        dismiss()
    }
}

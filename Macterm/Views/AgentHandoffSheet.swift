import SwiftUI

struct AgentHandoffSheet: View {
    let request: AgentHandoff
    @Environment(AppState.self) private var appState
    @Environment(ProjectStore.self) private var projectStore
    @Environment(WindowState.self) private var window
    @Environment(\.dismiss) private var dismiss

    @State private var target: ResumableAgentKind
    @State private var context = ""
    @State private var nextStep = ""
    @State private var origin: String?
    @State private var failure: String?
    @State private var reviewingTools = false
    @State private var tools: AgentTools.Review?
    @FocusState private var editingStep: Bool

    init(request: AgentHandoff) {
        self.request = request
        _target = State(initialValue: request.source == .codex ? .antigravity : .codex)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(request.source.agentIcon.rawValue)
                    .resizable().scaledToFit().frame(width: 28, height: 28)
                    .foregroundStyle(request.source.agentIcon.brandColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: request.title).font(.headline).lineLimit(1)
                    Text(verbatim: ProjectPath.homeContracted(request.directory))
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            Picker("Continue with", selection: $target) {
                ForEach(request.targets, id: \.self) { agent in
                    Text(verbatim: agent.productName).tag(agent)
                }
            }
            .pickerStyle(.segmented)
            TextField("What should \(target.productName) do next? (optional)", text: $nextStep, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(1 ... 4)
                .focused($editingStep)
            if let origin {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(origin).font(.subheadline.weight(.medium))
                        Spacer()
                        if !request.steps.isEmpty {
                            Menu("Add Earlier Context") {
                                ForEach(Array(request.steps.enumerated()), id: \.element.id) { index, step in
                                    Button {
                                        context += (context.isEmpty ? "" : "\n\n") + step.text
                                    } label: {
                                        Text(verbatim: "\(index + 1)   \(step.title)")
                                    }
                                }
                            }
                            .menuStyle(.borderlessButton).fixedSize()
                        }
                        Button("Clear") { context = "" }
                            .buttonStyle(.link)
                            .disabled(context.isEmpty)
                    }
                    TextEditor(text: $context)
                        .font(.body)
                        .accessibilityLabel("Handoff context")
                        .padding(6)
                        .background(.background, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
                }
                .frame(minHeight: 200, idealHeight: 275)
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 275)
            }
            Text("Remove private information before you send this text to \(target.productName). The original tab stays open.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if let tools {
                    let missing = tools.missing(from: request.source, in: target)
                    if !tools.unreadable.isEmpty {
                        Text("Cannot check all MCP settings.")
                    } else if !missing.isEmpty {
                        Text("Missing in \(target.productName) — \(missing.joined(separator: ", "))")
                            .lineLimit(2)
                            .help(missing.joined(separator: ", "))
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Button(AppCommand.shareAgentTools.title) { reviewingTools = true }
                    .fixedSize()
            }
            .font(.callout)
            .sheet(
                isPresented: $reviewingTools,
                onDismiss: { Task { tools = await AgentTools.shared.review() } },
                content: { AgentToolsSheet() }
            )
            if let failure {
                Text(failure).foregroundStyle(MactermTheme.failure)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Send to \(target.productName)") { send() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(origin == nil || tools == nil || (context + nextStep).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 480, idealWidth: 570, maxWidth: 800, maxHeight: 800)
        .task { await prepare() }
        .task {
            await appState.shareNewAgentTools()
            tools = await AgentTools.shared.review()
        }
    }

    private func prepare() async {
        guard origin == nil else { return }
        if let selection = request.selection {
            context = selection
            origin = String(localized: "Selected Text")
        } else if let transcript = await Task.detached(priority: .userInitiated, operation: { [request] in
            AgentConversation.recentText(kind: request.source, foregroundPID: request.pid, directory: request.directory)
        }).value {
            context = transcript
            origin = String(localized: "Recent Messages")
        } else {
            context = request.viewport ?? ""
            origin = String(localized: "Visible Terminal Text")
        }
        editingStep = true
    }

    private func send() {
        do {
            let brief = request.brief(context: context, nextStep: nextStep)
            let file = try AgentHandoffFile.write(brief)
            let reviewed = [nextStep, context].filter { !$0.isEmpty }.joined(separator: "\n\n")
            guard appState.continueAgent(
                request, with: target, delivery: (file, reviewed), in: window, projects: projectStore.projects
            )
            else {
                _ = unlink(file.path)
                failure = String(localized: "The source pane or folder changed. Open the handoff again.")
                return
            }
            Task.detached {
                try? await Task.sleep(for: .seconds(AgentHandoffFile.lifetime))
                _ = unlink(file.path)
            }
            dismiss()
        } catch {
            failure = String(localized: "Cannot save the handoff. Check the available disk space.")
        }
    }
}

import SwiftUI

struct AgentChangesView: View {
    let directory: String
    var initialFile: String?
    let onFeedback: (String) -> Void

    @State private var files: [AgentChanges.File] = []
    @State private var selected: AgentChanges.File?
    @State private var revision = 0
    @State private var loading = true
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Checkout Changes").font(.headline)
                Spacer()
                if let index {
                    Text(verbatim: "\(index + 1) / \(files.count)").monospacedDigit().foregroundStyle(MactermTheme.fgMuted)
                    Button("Previous File", systemImage: "chevron.left") { move(-1) }
                        .help("Previous File").disabled(index == 0)
                    Button("Next File", systemImage: "chevron.right") { move(1) }
                        .help("Next File").disabled(index + 1 == files.count)
                }
                Button("Refresh", systemImage: "arrow.clockwise") { revision += 1 }
                    .help("Refresh").disabled(loading)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(12)
            if !files.isEmpty {
                Picker("Changed File", selection: $selected) {
                    if selected == nil {
                        Text("Select a File").tag(nil as AgentChanges.File?)
                    }
                    ForEach(AgentChanges.Scope.allCases, id: \.self) { scope in
                        let group = files.filter { $0.scope == scope }
                        if !group.isEmpty {
                            Section(scope.title) {
                                ForEach(group, id: \.self) { file in
                                    Text(verbatim: file.path).tag(Optional(file))
                                }
                            }
                        }
                    }
                }
                .labelsHidden()
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
            Divider()
            if loading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let selected {
                AgentChangesFileView(file: selected, onFeedback: onFeedback)
                    .id(selected)
                    .onKeyPress(.leftArrow) {
                        move(-1)
                        return .handled
                    }
                    .onKeyPress(.rightArrow) {
                        move(1)
                        return .handled
                    }
            } else {
                Text(problem ?? (files.isEmpty ? String(localized: "No changes in this checkout.") :
                        String(localized: "This file has no changes in this checkout.")))
                    .foregroundStyle(MactermTheme.fgMuted)
                    .multilineTextAlignment(.center)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: revision) {
            let previous = selected
            loading = true
            problem = nil
            do {
                let result = try await AgentChanges.files(in: directory)
                try Task.checkCancellation()
                files = result
                if let previous, result.contains(previous) {
                    selected = previous
                } else if let initialFile {
                    selected = result.first { $0.matches(initialFile) }
                } else {
                    selected = result.first
                }
            } catch {
                guard !Task.isCancelled else { return }
                files = []
                selected = nil
                problem = failureMessage(error)
            }
            loading = false
        }
    }

    private var index: Int? {
        selected.flatMap { files.firstIndex(of: $0) }
    }

    private func move(_ offset: Int) {
        guard let index, files.indices.contains(index + offset) else { return }
        selected = files[index + offset]
    }
}

private extension AgentChanges.Scope {
    var title: String {
        switch self {
        case .staged: String(localized: "Staged")
        case .unstaged: String(localized: "Unstaged")
        case .untracked: String(localized: "Untracked")
        case .conflict: String(localized: "Conflict")
        }
    }
}

private func failureMessage(_ error: Error) -> String {
    switch error {
    case AgentChanges.Failure.tooLarge: String(localized: "The changes are too large to preview.")
    case AgentChanges.Failure.noPreview: String(localized: "No text preview is available for this file.")
    default: String(localized: "Cannot read Git changes in this folder.")
    }
}

private struct AgentChangesFileView: View {
    let file: AgentChanges.File
    let onFeedback: (String) -> Void

    @State private var lines: [AgentChanges.Line] = []
    @State private var selection: Int?
    @State private var problem: String?
    @State private var review: AgentChanges.Line?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(file.scope.title).foregroundStyle(MactermTheme.fgMuted)
                Spacer()
                if !lines.isEmpty {
                    Text(verbatim: "+\(lines.count { $0.kind == "+" })").foregroundStyle(MactermTheme.success)
                    Text(verbatim: "−\(lines.count { $0.kind == "-" })").foregroundStyle(MactermTheme.failure)
                }
            }
            .font(.callout.weight(.medium))
            .monospacedDigit()
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            if let problem {
                Text(problem).foregroundStyle(MactermTheme.fgMuted)
                    .multilineTextAlignment(.center).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if lines.isEmpty {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(lines, selection: $selection) { line in
                    let tint = line.kind == "+" ? MactermTheme.success : MactermTheme.failure
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: "\(line.number)")
                            .foregroundStyle(MactermTheme.fgMuted)
                            .frame(minWidth: 35, alignment: .trailing)
                        Text(verbatim: String(line.kind)).foregroundStyle(tint)
                        Text(verbatim: line.text).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.terminal(size: 12))
                    .padding(.vertical, 2)
                    .listRowInsets(EdgeInsets(top: line.startsHunk ? 8 : 0, leading: 4, bottom: 0, trailing: 6))
                    .listRowBackground(tint.opacity(line.kind == " " ? 0 : 0.11))
                    .listRowSeparator(.hidden)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .onKeyPress(.return) {
                    comment()
                    return .handled
                }
                .contextMenu(forSelectionType: Int.self) { ids in
                    if let id = ids.first, lines.indices.contains(id) {
                        Button("Comment on Line") { review = lines[id] }
                    }
                } primaryAction: { ids in
                    if let id = ids.first, lines.indices.contains(id) {
                        review = lines[id]
                    }
                }
                Divider()
                HStack {
                    Text(verbatim: file.path).lineLimit(1).truncationMode(.middle).help(file.path)
                        .foregroundStyle(MactermTheme.fgMuted)
                    Spacer()
                    Button("Comment on Line", systemImage: "text.bubble", action: comment)
                        .disabled(selection == nil)
                }
                .padding(10)
            }
        }
        .task {
            do {
                let result = try await AgentChanges.lines(for: file)
                try Task.checkCancellation()
                lines = result
                selection = result.first { $0.kind != " " }?.id
            } catch {
                guard !Task.isCancelled else { return }
                problem = failureMessage(error)
            }
        }
        .sheet(item: $review) { line in
            AgentChangesComment(file: file, line: line, onFeedback: onFeedback)
        }
    }

    private func comment() {
        guard let selection, lines.indices.contains(selection) else { return }
        review = lines[selection]
    }
}

private struct AgentChangesComment: View {
    let file: AgentChanges.File
    let line: AgentChanges.Line
    let onFeedback: (String) -> Void
    @State private var draft = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Comment on Line").font(.headline)
            Text(verbatim: line.location(in: file)).font(.terminal(.callout)).textSelection(.enabled)
            Text(verbatim: line.text).font(.terminal(size: 12)).lineLimit(4)
                .foregroundStyle(MactermTheme.fgMuted).textSelection(.enabled)
            TextField("Review comment", text: $draft, axis: .vertical).lineLimit(3 ... 8)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add to Prompt") {
                    onFeedback("\(line.location(in: file))\n\(draft)")
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

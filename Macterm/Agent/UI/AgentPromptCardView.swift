import SwiftUI

/// Native floating prompt card rendered above the composer when an agent
/// requests a permission decision or asks structured user questions.
///
/// Unrecognized PTY prompts route to `AgentInlinePTYDrawer` instead.
struct AgentPromptCardView: View {
    let prompt: AgentPendingPrompt
    let onRespond: (AgentPromptResponse) -> Void
    let onOpenInlinePTY: () -> Void

    var body: some View {
        Group {
            switch prompt {
            case let .permissionApproval(request):
                PermissionApprovalCard(
                    request: request,
                    onRespond: onRespond,
                    onOpenInlinePTY: onOpenInlinePTY
                )
            case let .userQuestion(request):
                UserQuestionCard(
                    request: request,
                    onRespond: onRespond
                )
            case let .unrecognizedPTYPrompt(ptyPrompt):
                UnrecognizedPTYNoticeBanner(
                    prompt: ptyPrompt,
                    onOpenInlinePTY: onOpenInlinePTY,
                    onDismiss: { onRespond(.dismissed(promptID: ptyPrompt.id)) }
                )
            }
        }
        .frame(maxWidth: AgentDesignTokens.contentMaxWidth)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

// MARK: - Permission Approval Card

private struct PermissionApprovalCard: View {
    let request: AgentPermissionRequest
    let onRespond: (AgentPromptResponse) -> Void
    let onOpenInlinePTY: () -> Void

    private var primaryApproveOption: AgentPromptOption? {
        request.options.first { $0.kind == .approveOnce } ?? request.options.first
    }

    private var denyOption: AgentPromptOption? {
        request.options.first { $0.kind == .deny }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: riskSymbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AgentDesignTokens.riskColor(for: request.riskLevel))

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: request.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MactermTheme.fg)
                    if let detail = request.detail, !detail.isEmpty {
                        Text(verbatim: detail)
                            .font(.system(size: 11.5))
                            .foregroundStyle(MactermTheme.fgMuted)
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: 8)

                let riskTint = AgentDesignTokens.riskColor(for: request.riskLevel)
                Text(riskLabel)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(riskTint)
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 2.5)
                    .background(riskTint.opacity(0.16), in: Capsule())
                    .overlay(Capsule().strokeBorder(riskTint.opacity(0.35), lineWidth: 1))
            }

            if !request.commandOrPatch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let lineCount = max(
                    1,
                    request.commandOrPatch
                        .trimmingCharacters(in: .newlines)
                        .split(separator: "\n", omittingEmptySubsequences: false)
                        .count
                )
                let commandHeight = min(150, max(36, CGFloat(lineCount) * 17 + 18))
                ScrollView([.vertical, .horizontal]) {
                    Text(verbatim: request.commandOrPatch)
                        .font(.terminal(size: 11.5))
                        .foregroundStyle(MactermTheme.fg)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                }
                .frame(height: commandHeight)
                .background(MactermTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(MactermTheme.border, lineWidth: 1)
                )
            }

            HStack(spacing: 8) {
                Button {
                    onOpenInlinePTY()
                } label: {
                    Label("Peek PTY", systemImage: "terminal")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(MactermTheme.fgMuted)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Answer directly in the live terminal"))

                Spacer(minLength: 8)

                ForEach(request.options) { option in
                    permissionButton(for: option)
                }
            }
        }
        .padding(14)
        .padding(.leading, 4)
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(AgentDesignTokens.riskColor(for: request.riskLevel))
                .frame(width: 3)
                .padding(.vertical, 10)
                .padding(.leading, 4)
        }
        .glassPanel(cornerRadius: AgentDesignTokens.cardCornerRadius)
    }

    @ViewBuilder
    private func permissionButton(for option: AgentPromptOption) -> some View {
        let isPrimary = option.id == primaryApproveOption?.id
        let isDeny = option.id == denyOption?.id
        Button {
            onRespond(.permissionDecision(promptID: request.id, optionID: option.id))
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: option.label)
                    .font(.system(size: 12, weight: isPrimary ? .semibold : .medium))
                if isPrimary {
                    Text(verbatim: "⌘↩")
                        .font(.terminal(size: 10))
                        .opacity(0.75)
                } else if isDeny {
                    Text(verbatim: "Esc")
                        .font(.terminal(size: 10))
                        .opacity(0.65)
                }
            }
            .foregroundStyle(buttonForeground(for: option.kind))
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(buttonBackground(for: option.kind), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(buttonBorder(for: option.kind), lineWidth: 1)
            )
        }
        .buttonStyle(AgentCardButtonStyle())
        .modifier(PermissionOptionShortcutModifier(isPrimary: isPrimary, isDeny: isDeny))
    }

    private var riskSymbol: String {
        switch request.riskLevel {
        case .low: "checkmark.shield"
        case .medium: "exclamationmark.shield"
        case .high: "exclamationmark.triangle.fill"
        }
    }

    private var riskLabel: String {
        switch request.riskLevel {
        case .low: String(localized: "Low Risk", comment: "Permission approval risk level")
        case .medium: String(localized: "Review", comment: "Permission approval risk level")
        case .high: String(localized: "High Risk", comment: "Permission approval risk level")
        }
    }

    private func buttonForeground(for kind: AgentPromptOption.Kind) -> Color {
        switch kind {
        case .approveOnce:
            MactermTheme.bg
        case .deny:
            MactermTheme.failure
        case .approveSession,
             .choice:
            MactermTheme.fg
        }
    }

    private func buttonBackground(for kind: AgentPromptOption.Kind) -> Color {
        switch kind {
        case .approveOnce:
            MactermTheme.accent
        case .deny:
            MactermTheme.failure.opacity(0.12)
        case .approveSession,
             .choice:
            MactermTheme.surface
        }
    }

    private func buttonBorder(for kind: AgentPromptOption.Kind) -> Color {
        switch kind {
        case .approveOnce:
            MactermTheme.accent.opacity(0.4)
        case .deny:
            MactermTheme.failure.opacity(0.28)
        case .approveSession,
             .choice:
            MactermTheme.border
        }
    }
}

// MARK: - User Question Card

private struct UserQuestionCard: View {
    let request: AgentUserQuestionRequest
    let onRespond: (AgentPromptResponse) -> Void

    @State
    private var selectedByQuestion: [String: Set<String>] = [:]
    @State
    private var freeformByQuestion: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "questionmark.bubble.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(MactermTheme.warning)
                Text(verbatim: request.title ?? String(localized: "Agent Needs Your Input"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(MactermTheme.fg)
                Spacer(minLength: 0)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(request.questions) { question in
                        questionSection(question)
                    }
                }
            }
            .frame(maxHeight: 240)

            HStack(spacing: 8) {
                Spacer()
                Button {
                    onRespond(.dismissed(promptID: request.id))
                } label: {
                    Text("Dismiss")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(MactermTheme.fgMuted)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(MactermTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(AgentCardButtonStyle())
                .keyboardShortcut(.escape, modifiers: [])

                Button {
                    submitAnswers()
                } label: {
                    HStack(spacing: 5) {
                        Text("Submit")
                            .font(.system(size: 12, weight: .semibold))
                        Text(verbatim: "⌘↩")
                            .font(.terminal(size: 10))
                            .opacity(0.75)
                    }
                    .foregroundStyle(MactermTheme.bg)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(MactermTheme.accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(AgentCardButtonStyle())
                .disabled(!hasAnyAnswer)
                .keyboardShortcut(.return, modifiers: [.command])
            }
        }
        .padding(14)
        .padding(.leading, 4)
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(MactermTheme.warning)
                .frame(width: 3)
                .padding(.vertical, 10)
                .padding(.leading, 4)
        }
        .glassPanel(cornerRadius: AgentDesignTokens.cardCornerRadius)
        .onChange(of: request.id) { _, _ in
            selectedByQuestion = [:]
            freeformByQuestion = [:]
        }
    }

    private func questionSection(_ question: AgentPromptQuestion) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let header = question.header, !header.isEmpty {
                Text(verbatim: header)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MactermTheme.fgDim)
                    .textCase(.uppercase)
            }
            Text(verbatim: question.prompt)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(MactermTheme.fg)
                .fixedSize(horizontal: false, vertical: true)

            if !question.options.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(question.options) { option in
                        let isSelected = selectedByQuestion[question.id]?.contains(option.label) ?? false
                        Button {
                            toggleOption(option.label, for: question)
                        } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: selectionGlyph(
                                    selected: isSelected,
                                    multi: question.allowsMultipleSelection
                                ))
                                .font(.system(size: 12))
                                .foregroundStyle(isSelected ? MactermTheme.accent : MactermTheme.fgDim)
                                .padding(.top, 1)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: option.label)
                                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                        .foregroundStyle(MactermTheme.fg)
                                    if let desc = option.description, !desc.isEmpty {
                                        Text(verbatim: desc)
                                            .font(.system(size: 11))
                                            .foregroundStyle(MactermTheme.fgMuted)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(
                                isSelected ? MactermTheme.accentSoft : MactermTheme.surface,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(isSelected ? MactermTheme.accent.opacity(0.45) : MactermTheme.border, lineWidth: 1)
                            )
                        }
                        .buttonStyle(AgentCardButtonStyle())
                    }
                }
            }

            if question.allowsFreeform || question.options.isEmpty {
                let textBinding = Binding<String>(
                    get: { freeformByQuestion[question.id] ?? "" },
                    set: { freeformByQuestion[question.id] = $0 }
                )
                Group {
                    if question.isSecret {
                        SecureField(String(localized: "Type your answer…"), text: textBinding)
                    } else {
                        TextField(String(localized: "Or type a custom response…"), text: textBinding)
                    }
                }
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(MactermTheme.fg)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(MactermTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(MactermTheme.border, lineWidth: 1)
                )
            }
        }
    }

    private func selectionGlyph(selected: Bool, multi: Bool) -> String {
        if multi {
            return selected ? "checkmark.square.fill" : "square"
        }
        return selected ? "largecircle.fill.circle" : "circle"
    }

    private func toggleOption(_ label: String, for question: AgentPromptQuestion) {
        var set = selectedByQuestion[question.id] ?? []
        if question.allowsMultipleSelection {
            if set.contains(label) {
                set.remove(label)
            } else {
                set.insert(label)
            }
        } else {
            set = [label]
        }
        selectedByQuestion[question.id] = set
    }

    private var hasAnyAnswer: Bool {
        for question in request.questions {
            if let set = selectedByQuestion[question.id], !set.isEmpty {
                return true
            }
            if let text = freeformByQuestion[question.id]?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return true
            }
        }
        return false
    }

    private func submitAnswers() {
        var answers: [String: [String]] = [:]
        for question in request.questions {
            var collected = Array(selectedByQuestion[question.id] ?? [])
            if let custom = freeformByQuestion[question.id]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !custom.isEmpty
            {
                collected.append(custom)
            }
            if !collected.isEmpty {
                answers[question.id] = collected
            }
        }
        onRespond(.questionAnswers(promptID: request.id, answers: answers))
    }
}

// MARK: - Unrecognized PTY Prompt Banner

private struct UnrecognizedPTYNoticeBanner: View {
    let prompt: AgentUnrecognizedPTYPrompt
    let onOpenInlinePTY: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "terminal.fill")
                .font(.system(size: 13))
                .foregroundStyle(MactermTheme.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text("Interactive terminal prompt detected")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(MactermTheme.fg)
                Text(verbatim: prompt.reason)
                    .font(.system(size: 11))
                    .foregroundStyle(MactermTheme.fgMuted)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button("Open Terminal") { onOpenInlinePTY() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(MactermTheme.fgMuted)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .glassPanel(cornerRadius: 12)
    }
}

private struct PermissionOptionShortcutModifier: ViewModifier {
    let isPrimary: Bool
    let isDeny: Bool

    func body(content: Content) -> some View {
        if isPrimary {
            content.keyboardShortcut(.return, modifiers: [.command])
        } else if isDeny {
            content.keyboardShortcut(.escape, modifiers: [])
        } else {
            content
        }
    }
}

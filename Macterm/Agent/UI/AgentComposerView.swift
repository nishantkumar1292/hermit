import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Floating native macOS composer inspired by Linear and Craft.
///
/// Features an auto-growing AppKit multi-line text input (`↩` send, `⇧↩` newline,
/// `⌘↩` force send, `Esc` interrupt or close popover), inline `/` command/skill
/// autocomplete, `@` workspace file mention autocomplete, drag-and-drop file and
/// image attachments, and compact footer pills for model, reasoning effort, and
/// approval policy.
struct AgentComposerView: View {
    let session: AgentSessionState
    @Binding
    var draftText: String
    @Binding
    var attachments: [AgentAttachment]
    let focusRequestTick: Int
    let onSend: (String, [AgentAttachment]) -> Void
    let onInterrupt: () -> Void
    let onSelectModel: (String) -> Void
    let onSelectEffort: (AgentReasoningEffort) -> Void
    let onSelectApprovalPolicy: (AgentApprovalPolicy) -> Void
    let onRegisterFocusAction: ((() -> Void)?) -> Void
    var hasPendingPermissionApproval = false
    var onApprovePendingPermission: (() -> Void)?
    var onUnhandledEscape: (() -> Bool)?

    @State
    private var editorHeight: CGFloat = 38
    @State
    private var cursorUTF16Offset = 0
    @State
    private var selectedPopoverIndex = 0
    @State
    private var workspaceFiles: [String] = []
    @State
    private var indexedDirectory = ""
    @State
    private var isDropTargeted = false
    @State
    private var pendingCursorOverride: Int?
    @State
    private var dismissedTriggerSignature: String?

    private var activeSession: AgentSessionState { session.activeSession }
    private var isRunning: Bool { activeSession.runState.isRunning }

    private var rawTrigger: AgentComposerTrigger? {
        let clampedOffset = min(max(0, cursorUTF16Offset), draftText.utf16.count)
        let utf16Index = draftText.utf16.index(draftText.utf16.startIndex, offsetBy: clampedOffset)
        guard let stringIndex = utf16Index.samePosition(in: draftText) else { return nil }
        return AgentComposerAutocomplete.detectTrigger(in: draftText, cursorIndex: stringIndex)
    }

    private var currentTriggerSignature: String? {
        switch rawTrigger {
        case let .slash(query, range):
            "slash:\(query):\(draftText.distance(from: draftText.startIndex, to: range.lowerBound))"
        case let .fileMention(query, range):
            "file:\(query):\(draftText.distance(from: draftText.startIndex, to: range.lowerBound))"
        case nil:
            nil
        }
    }

    private var activeTrigger: AgentComposerTrigger? {
        guard let trigger = rawTrigger else { return nil }
        if let dismissedTriggerSignature, dismissedTriggerSignature == currentTriggerSignature {
            return nil
        }
        return trigger
    }

    private var slashCandidates: [AgentComposerSlashCandidate] {
        guard case let .slash(query, _) = activeTrigger else { return [] }
        return AgentComposerAutocomplete.slashCandidates(
            query: query,
            commands: session.slashCommands,
            skills: session.skills
        )
    }

    private var fileCandidates: [AgentComposerFileCandidate] {
        guard case let .fileMention(query, _) = activeTrigger else { return [] }
        return AgentComposerAutocomplete.fileCandidates(
            query: query,
            relativePaths: workspaceFiles,
            workingDirectory: activeSession.workingDirectory
        )
    }

    private var popoverItemCount: Int {
        switch activeTrigger {
        case .slash: slashCandidates.count
        case .fileMention: fileCandidates.count
        case nil: 0
        }
    }

    private var canSubmit: Bool {
        !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if popoverItemCount > 0 {
                autocompletePopover
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            VStack(alignment: .leading, spacing: 8) {
                if !attachments.isEmpty {
                    attachmentsRow
                }

                ZStack(alignment: .topLeading) {
                    if draftText.isEmpty {
                        Text(placeholderText)
                            .font(.system(size: 13.5))
                            .foregroundStyle(MactermTheme.fgDim)
                            .padding(.top, 7)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }

                    AgentComposerTextView(
                        text: $draftText,
                        measuredHeight: $editorHeight,
                        cursorUTF16Offset: $cursorUTF16Offset,
                        pendingCursorOverride: $pendingCursorOverride,
                        focusRequestTick: focusRequestTick,
                        hasOpenPopover: popoverItemCount > 0,
                        hasPendingPermissionApproval: hasPendingPermissionApproval,
                        onSubmit: { force in handleSubmit(force: force) },
                        onApprovePendingPermission: { onApprovePendingPermission?() },
                        onEscape: { handleEscape() },
                        onMovePopoverSelection: { delta in movePopoverSelection(delta) },
                        onAcceptPopoverSelection: { acceptPopoverSelection() },
                        onRegisterFocus: onRegisterFocusAction
                    )
                    .frame(height: editorHeight)
                }

                footerBar
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 9)
            .background(
                MactermTheme.bg.opacity(0.96),
                in: RoundedRectangle(cornerRadius: AgentDesignTokens.cardCornerRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: AgentDesignTokens.cardCornerRadius, style: .continuous)
                    .strokeBorder(
                        isDropTargeted ? MactermTheme.accent : MactermTheme.border,
                        lineWidth: isDropTargeted ? 1.5 : 1
                    )
            )
            .shadow(
                color: MactermTheme.colorScheme == .light ? Color.black.opacity(0.08) : Color.black.opacity(0.28),
                radius: 14,
                x: 0,
                y: 4
            )
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                handleFileDrop(providers)
            }
        }
        .frame(maxWidth: AgentDesignTokens.contentMaxWidth)
        .padding(.horizontal, AgentDesignTokens.horizontalInset)
        .padding(.bottom, 14)
        .task(id: activeSession.workingDirectory) {
            await refreshWorkspaceIndexIfNeeded(directory: activeSession.workingDirectory)
        }
        .onChange(of: activeTrigger) { _, _ in
            selectedPopoverIndex = 0
        }
        .onChange(of: draftText) { _, _ in
            dismissedTriggerSignature = nil
        }
        .onChange(of: cursorUTF16Offset) { _, _ in
            if dismissedTriggerSignature != currentTriggerSignature {
                dismissedTriggerSignature = nil
            }
        }
    }

    private var placeholderText: String {
        if activeSession.mode != .nativeProtocol {
            return String(localized: "Message \(activeSession.harnessKind.displayName)… (/ for skills, @ for files)")
        }
        return String(localized: "Ask \(activeSession.harnessKind.displayName) anything… (/ for skills, @ for files)")
    }

    // MARK: - Attachments

    private var attachmentsRow: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(attachments) { item in
                    HStack(spacing: 5) {
                        Image(systemName: attachmentSymbol(for: item.kind))
                            .font(.system(size: 11))
                            .foregroundStyle(MactermTheme.accent)
                        Text(verbatim: item.displayName)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(MactermTheme.fg)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 160)
                        Button {
                            attachments.removeAll { $0.id == item.id }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(MactermTheme.fgMuted)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(MactermTheme.surface, in: Capsule())
                    .overlay(Capsule().strokeBorder(MactermTheme.border, lineWidth: 1))
                }
            }
        }
        .scrollIndicators(.never)
    }

    private func attachmentSymbol(for kind: AgentAttachment.Kind) -> String {
        switch kind {
        case .image: "photo"
        case .media: "film"
        case .file: "doc"
        }
    }

    // MARK: - Inline Autocomplete Popover

    private var popoverListHeight: CGFloat {
        let rowHeight: CGFloat = 32
        let visibleRows = min(6, max(1, popoverItemCount))
        return CGFloat(visibleRows) * rowHeight
    }

    private var autocompletePopover: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 2) {
                    switch activeTrigger {
                    case .slash:
                        ForEach(Array(slashCandidates.enumerated()), id: \.element.id) { index, item in
                            Button {
                                applySlashCandidate(item)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: item.kind == .skill ? "sparkles" : "command")
                                        .font(.system(size: 11))
                                        .foregroundStyle(item.isRecommended ? MactermTheme.accent : MactermTheme.fgMuted)
                                        .frame(width: 16)

                                    Text(verbatim: item.title)
                                        .font(.terminal(size: 12, weight: .semibold))
                                        .foregroundStyle(MactermTheme.fg)

                                    if let badge = item.badge, !badge.isEmpty {
                                        Text(verbatim: badge)
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(item.isRecommended ? MactermTheme.accent : MactermTheme.fgDim)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1.5)
                                            .background(
                                                item.isRecommended ? MactermTheme.accentSoft : MactermTheme.surface,
                                                in: Capsule()
                                            )
                                    }

                                    Text(verbatim: item.description)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(MactermTheme.fgMuted)
                                        .lineLimit(1)
                                        .truncationMode(.tail)

                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(minHeight: 30)
                                .background(
                                    index == selectedPopoverIndex ? MactermTheme.accentSoft : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                            .id(index)
                        }

                    case .fileMention:
                        ForEach(Array(fileCandidates.enumerated()), id: \.element.id) { index, file in
                            Button {
                                applyFileCandidate(file)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "doc.text")
                                        .font(.system(size: 11))
                                        .foregroundStyle(MactermTheme.fgMuted)
                                        .frame(width: 16)
                                    Text(verbatim: file.filename)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(MactermTheme.fg)
                                    Text(verbatim: file.relativePath)
                                        .font(.terminal(size: 11))
                                        .foregroundStyle(MactermTheme.fgDim)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(minHeight: 30)
                                .background(
                                    index == selectedPopoverIndex ? MactermTheme.accentSoft : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                            .id(index)
                        }

                    case nil:
                        EmptyView()
                    }
                }
            }
            .frame(height: popoverListHeight)
            .onChange(of: selectedPopoverIndex) { _, newIndex in
                proxy.scrollTo(newIndex, anchor: .center)
            }
        }
        .padding(6)
        .glassPanel(cornerRadius: 12)
    }

    // MARK: - Footer Controls

    private var footerBar: some View {
        HStack(spacing: 6) {
            Button {
                pickAttachments()
            } label: {
                Image(systemName: "paperclip")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MactermTheme.fgMuted)
                    .frame(width: 24, height: 24)
                    .background(MactermTheme.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(AgentCardButtonStyle())
            .help(String(localized: "Attach files or images"))

            if !activeSession.availableModels.isEmpty || activeSession.modelName != nil {
                modelPickerMenu
            }

            if activeSession.mode == .nativeProtocol {
                effortPickerMenu
                approvalPolicyMenu
            }

            Spacer(minLength: 8)

            if !activeSession.totalTokenUsage.isEmpty {
                Text(verbatim: "\(AgentDesignTokens.formatTokenCount(activeSession.totalTokenUsage.totalTokens)) tok")
                    .font(.terminal(size: 10.5))
                    .foregroundStyle(MactermTheme.fgDim)
            }

            if isRunning {
                Button(action: onInterrupt) {
                    HStack(spacing: 4) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9))
                        Text("Stop")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(MactermTheme.failure)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(MactermTheme.failure.opacity(0.14), in: Capsule())
                    .overlay(Capsule().strokeBorder(MactermTheme.failure.opacity(0.3), lineWidth: 1))
                }
                .buttonStyle(AgentCardButtonStyle())
                .help(String(localized: "Stop current turn (Esc)"))
            }

            Button {
                handleSubmit(force: true)
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(canSubmit ? MactermTheme.bg : MactermTheme.fgDim)
                    .frame(width: 26, height: 26)
                    .background(
                        canSubmit ? MactermTheme.accent : MactermTheme.surface,
                        in: Circle()
                    )
            }
            .buttonStyle(AgentCardButtonStyle())
            .disabled(!canSubmit)
            .help(String(localized: "Send message (↩)"))
        }
    }

    private var modelPickerMenu: some View {
        let label = activeSession.modelName ?? String(localized: "Model")
        return Menu {
            if activeSession.availableModels.isEmpty {
                Text(verbatim: label)
            } else {
                ForEach(activeSession.availableModels) { option in
                    Button {
                        onSelectModel(option.id)
                    } label: {
                        if option.id == activeSession.modelName || option.displayName == activeSession.modelName {
                            Label(option.displayName, systemImage: "checkmark")
                        } else {
                            Text(verbatim: option.displayName)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "cpu")
                    .font(.system(size: 10))
                Text(verbatim: label)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundStyle(MactermTheme.fgMuted)
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(MactermTheme.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var effortPickerMenu: some View {
        let current = activeSession.reasoningEffort ?? .medium
        let available = activeSession.availableModels
            .first { $0.id == activeSession.modelName || $0.displayName == activeSession.modelName }?
            .supportedEfforts ?? AgentReasoningEffort.allCases
        return Menu {
            ForEach(available) { effort in
                Button {
                    onSelectEffort(effort)
                } label: {
                    if effort == current {
                        Label(AgentDesignTokens.localizedEffort(effort), systemImage: "checkmark")
                    } else {
                        Text(AgentDesignTokens.localizedEffort(effort))
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "dial.medium")
                    .font(.system(size: 10))
                Text(AgentDesignTokens.localizedEffort(current))
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(MactermTheme.fgMuted)
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(MactermTheme.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var approvalPolicyMenu: some View {
        Menu {
            ForEach(AgentApprovalPolicy.allCases) { policy in
                Button {
                    onSelectApprovalPolicy(policy)
                } label: {
                    if policy == activeSession.approvalPolicy {
                        Label(AgentDesignTokens.localizedApprovalPolicy(policy), systemImage: "checkmark")
                    } else {
                        Text(AgentDesignTokens.localizedApprovalPolicy(policy))
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.shield")
                    .font(.system(size: 10))
                Text(AgentDesignTokens.localizedApprovalPolicy(activeSession.approvalPolicy))
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(MactermTheme.fgMuted)
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(MactermTheme.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    // MARK: - Actions

    private func handleSubmit(force: Bool) {
        if popoverItemCount > 0, !force {
            acceptPopoverSelection()
            return
        }
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }
        if isRunning, !force {
            return
        }
        let payload = draftText
        let attached = attachments
        draftText = ""
        attachments = []
        cursorUTF16Offset = 0
        pendingCursorOverride = 0
        onSend(payload, attached)
    }

    private func handleEscape() -> Bool {
        if popoverItemCount > 0 {
            // Dismiss either `/` or `@` autocomplete popover without disturbing typed text.
            dismissedTriggerSignature = currentTriggerSignature
            selectedPopoverIndex = 0
            return true
        }
        if let onUnhandledEscape {
            return onUnhandledEscape()
        }
        if isRunning {
            onInterrupt()
            return true
        }
        return false
    }

    private func movePopoverSelection(_ delta: Int) {
        guard popoverItemCount > 0 else { return }
        selectedPopoverIndex = (selectedPopoverIndex + delta + popoverItemCount) % popoverItemCount
    }

    private func acceptPopoverSelection() {
        switch activeTrigger {
        case .slash:
            guard slashCandidates.indices.contains(selectedPopoverIndex) else { return }
            applySlashCandidate(slashCandidates[selectedPopoverIndex])
        case .fileMention:
            guard fileCandidates.indices.contains(selectedPopoverIndex) else { return }
            applyFileCandidate(fileCandidates[selectedPopoverIndex])
        case nil:
            break
        }
    }

    private func applySlashCandidate(_ candidate: AgentComposerSlashCandidate) {
        guard case let .slash(_, range) = activeTrigger else { return }
        let result = AgentComposerAutocomplete.applyingReplacement(
            candidate.insertText,
            to: draftText,
            range: range
        )
        draftText = result.text
        let utf16Offset = result.text.utf16.distance(from: result.text.utf16.startIndex, to: result.cursorIndex)
        cursorUTF16Offset = utf16Offset
        pendingCursorOverride = utf16Offset
    }

    private func applyFileCandidate(_ candidate: AgentComposerFileCandidate) {
        guard case let .fileMention(_, range) = activeTrigger else { return }
        let result = AgentComposerAutocomplete.applyingReplacement(
            "@\(candidate.relativePath) ",
            to: draftText,
            range: range
        )
        draftText = result.text
        let utf16Offset = result.text.utf16.distance(from: result.text.utf16.startIndex, to: result.cursorIndex)
        cursorUTF16Offset = utf16Offset
        pendingCursorOverride = utf16Offset
    }

    private func pickAttachments() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if !activeSession.workingDirectory.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: activeSession.workingDirectory, isDirectory: true)
        }
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if let attachment = AgentComposerAutocomplete.attachment(for: url),
               !attachments.contains(where: { $0.path == attachment.path })
            {
                attachments.append(attachment)
            }
        }
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            accepted = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL? = if let data = item as? Data {
                    URL(dataRepresentation: data, relativeTo: nil)
                } else if let direct = item as? URL {
                    direct
                } else {
                    nil
                }
                guard let url else { return }
                Task { @MainActor in
                    if let attachment = AgentComposerAutocomplete.attachment(for: url),
                       !attachments.contains(where: { $0.path == attachment.path })
                    {
                        attachments.append(attachment)
                    }
                }
            }
        }
        return accepted
    }

    private func refreshWorkspaceIndexIfNeeded(directory: String) async {
        guard !directory.isEmpty, directory != indexedDirectory else { return }
        indexedDirectory = directory
        let indexed = await Task.detached(priority: .utility) {
            AgentComposerAutocomplete.indexWorkspaceFiles(at: directory)
        }.value
        if indexedDirectory == directory {
            workspaceFiles = indexed
        }
    }
}

// MARK: - AppKit Auto-Growing Composer TextView

private struct AgentComposerTextView: NSViewRepresentable {
    @Binding
    var text: String
    @Binding
    var measuredHeight: CGFloat
    @Binding
    var cursorUTF16Offset: Int
    @Binding
    var pendingCursorOverride: Int?
    let focusRequestTick: Int
    let hasOpenPopover: Bool
    let hasPendingPermissionApproval: Bool
    let onSubmit: (Bool) -> Void
    let onApprovePendingPermission: () -> Void
    let onEscape: () -> Bool
    let onMovePopoverSelection: (Int) -> Void
    let onAcceptPopoverSelection: () -> Void
    let onRegisterFocus: ((() -> Void)?) -> Void

    private static let minHeight: CGFloat = 38
    private static let maxHeight: CGFloat = 180

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        let textView = ComposerNSTextView()
        textView.drawsBackground = false
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.allowsUndo = true
        textView.font = NSFont.systemFont(ofSize: 13.5)
        textView.textColor = MactermTheme.nsFg
        textView.insertionPointColor = MactermTheme.nsAccent
        textView.textContainerInset = NSSize(width: 2, height: 6)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.delegate = context.coordinator
        textView.string = text

        context.coordinator.textView = textView
        configureKeyHandlers(on: textView, coordinator: context.coordinator)

        scrollView.documentView = textView

        let focusAction: () -> Void = { [weak textView] in
            guard let textView, let window = textView.window else { return }
            window.makeFirstResponder(textView)
        }
        DispatchQueue.main.async {
            onRegisterFocus(focusAction)
            context.coordinator.recalculateHeight()
        }

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? ComposerNSTextView else { return }
        configureKeyHandlers(on: textView, coordinator: context.coordinator)
        textView.textColor = MactermTheme.nsFg
        textView.insertionPointColor = MactermTheme.nsAccent

        if textView.string != text {
            textView.string = text
            context.coordinator.recalculateHeight()
        }

        if let override = pendingCursorOverride {
            let clamped = min(max(0, override), textView.string.utf16.count)
            textView.setSelectedRange(NSRange(location: clamped, length: 0))
            DispatchQueue.main.async {
                pendingCursorOverride = nil
            }
        }

        if context.coordinator.lastFocusTick != focusRequestTick {
            context.coordinator.lastFocusTick = focusRequestTick
            DispatchQueue.main.async { [weak textView] in
                guard let textView, let window = textView.window else { return }
                window.makeFirstResponder(textView)
            }
        }
    }

    static func dismantleNSView(_: NSScrollView, coordinator: Coordinator) {
        coordinator.parent.onRegisterFocus(nil)
    }

    private func configureKeyHandlers(on textView: ComposerNSTextView, coordinator: Coordinator) {
        textView.onKeyCommand = { [weak coordinator] event in
            guard let coordinator else { return false }
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            switch event.keyCode {
            case 36,
                 76: // Return / Keypad Enter
                if flags == .shift {
                    return false // Insert newline natively.
                }
                if flags == .command {
                    if coordinator.parent.hasPendingPermissionApproval {
                        coordinator.parent.onApprovePendingPermission()
                        return true
                    }
                    coordinator.parent.onSubmit(true)
                    return true
                }
                if flags.isEmpty {
                    coordinator.parent.onSubmit(false)
                    return true
                }
                return false
            case 53: // Escape
                if flags.isEmpty {
                    return coordinator.parent.onEscape()
                }
                return false
            case 125: // Down Arrow
                if coordinator.parent.hasOpenPopover, flags.isEmpty {
                    coordinator.parent.onMovePopoverSelection(1)
                    return true
                }
                return false
            case 126: // Up Arrow
                if coordinator.parent.hasOpenPopover, flags.isEmpty {
                    coordinator.parent.onMovePopoverSelection(-1)
                    return true
                }
                return false
            case 48: // Tab
                if coordinator.parent.hasOpenPopover, flags.isEmpty {
                    coordinator.parent.onAcceptPopoverSelection()
                    return true
                }
                return false
            default:
                return false
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AgentComposerTextView
        weak var textView: ComposerNSTextView?
        var lastFocusTick: Int

        init(parent: AgentComposerTextView) {
            self.parent = parent
            lastFocusTick = parent.focusRequestTick
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            let updated = textView.string
            if parent.text != updated {
                parent.text = updated
            }
            parent.cursorUTF16Offset = textView.selectedRange().location
            recalculateHeight()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            let location = textView.selectedRange().location
            if parent.cursorUTF16Offset != location {
                parent.cursorUTF16Offset = location
            }
        }

        func recalculateHeight() {
            guard let textView, let layoutManager = textView.layoutManager, let container = textView.textContainer else {
                return
            }
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container).height + textView.textContainerInset.height * 2
            let clamped = min(AgentComposerTextView.maxHeight, max(AgentComposerTextView.minHeight, ceil(used)))
            if abs(parent.measuredHeight - clamped) >= 1 {
                DispatchQueue.main.async { [weak self] in
                    self?.parent.measuredHeight = clamped
                }
            }
        }
    }

    final class ComposerNSTextView: NSTextView {
        var onKeyCommand: ((NSEvent) -> Bool)?

        override func keyDown(with event: NSEvent) {
            if !hasMarkedText(), onKeyCommand?(event) == true {
                return
            }
            super.keyDown(with: event)
        }
    }
}

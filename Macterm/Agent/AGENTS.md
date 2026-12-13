# Rich Agent Canvas

This file loads when you work in `Macterm/Agent/`. The root `AGENTS.md` has the build, the architecture and the conventions.

## Architecture

A pane runs in one of two modes (`PaneViewMode`): raw Ghostty terminal (`.terminal`) or Rich Agent Canvas (`.agentCanvas`).

- **Never destroy a Ghostty surface on a mode switch.** When a terminal pane switches into Rich Companion View (`AppState.toggleAgentViewMode`), `TerminalPane` keeps `TerminalSurface` mounted with `isHiddenInLayout = true` (`NSView.isHidden = true` and `GhosttyTerminalNSView.hiddenInLayout = true`). Switching back to raw terminal is instant, with no resize or session loss.
- **Dedicated agent tabs spawn no shell until asked.** A tab created through `AppState.createAgentTab` starts in `.agentCanvas` with its `AgentSessionController` and creates a `SurfaceScrollView` only when the user opens Raw PTY (`HotkeyAction.toggleAgentView`) or Peek Raw Terminal (`HotkeyAction.toggleAgentPTYDrawer`).
- **Inline PTY drawer (`AgentInlinePTYDrawer`).** Re-parents the pane's live `SurfaceScrollView` above `AgentComposerView` when an unrecognized interactive terminal prompt arrives (`AgentPendingPrompt.unrecognizedPTYPrompt`) or when the user invokes Peek Raw Terminal.
- **Pane-owned canvas web view (`AgentCanvasCoordinator`, `AgentCanvasWebView`).** Owned on `Pane` like `_nsView` and torn down only in `Pane.destroySurface`. `dismantleNSView` does nothing. All web assets live offline in `Macterm/Resources/AgentCanvas/`.
- **Persistence.** `PaneSnapshot` persists optional `viewMode` and `agentConfig` (`AgentSessionConfiguration`) with no schema bump. `WorkspaceSerializer.pruningDeadLocalPanes` keeps dedicated `.agentCanvas` panes across restarts so they resume by `externalSessionID`.
- **Focus restoration.** `FocusRestoration` routes focus to `Pane.focusAgentComposerAction` while a pane is in `.agentCanvas` with its inline PTY drawer closed, so dismissing a sheet or the command palette never sends keys to a hidden Ghostty surface.

## Folders

- `Core/`: `AgentTypes.swift`, `AgentBlock.swift`, `AgentSubagentAndSwarm.swift`, `AgentSessionState.swift`, `AgentAdapter.swift`, `SessionTransport.swift`, `InteractivePromptDetector.swift`, `SkillDiscovery.swift`, `AgentSessionController.swift`.
- `Adapters/`: `CodexAdapter.swift`, `ClaudeCodeAdapter.swift`, `AntigravityAdapter.swift`, `GenericACPAdapter.swift`, `PTYSemanticFallbackAdapter.swift`, `JSONRPCStdioClient.swift`, `SQLiteReadOnlyStore.swift`.
- `Canvas/`: `CanvasDocumentModels.swift`, `CanvasThemeTokens.swift`, `HTMLContentClassifier.swift`, `HermitMediaPolicy.swift`, `HermitMediaSchemeHandler.swift`, `HermitWidgetSchemeHandler.swift`, `AgentCanvasCoordinator.swift`, `AgentCanvasWebView.swift`.
- `UI/`: `AgentDesignTokens.swift`, `AgentCanvasSnapshotMapper.swift`, `AgentHeaderBar.swift`, `AgentSubagentBreadcrumb.swift`, `AgentPromptCardView.swift`, `AgentInlinePTYDrawer.swift`, `AgentComposerAutocomplete.swift`, `AgentComposerView.swift`, `AgentInspectorDrawer.swift`, `NewAgentTabSheet.swift`, `AgentPaneView.swift`.

import AppKit
import SwiftUI

/// Slide-up live Ghostty terminal drawer shown above the composer whenever
/// an unrecognized interactive PTY prompt occurs (TUI picker, OAuth login,
/// custom CLI menu) or when the user invokes Peek Raw Terminal (`⌘⇧P`).
///
/// Re-parents the pane's existing `SurfaceScrollView` and `GhosttyTerminalNSView`
/// directly so the running session stays live, interactive, and focused with
/// zero restart or state loss.
struct AgentInlinePTYDrawer: View {
    let pane: Pane
    let reason: String?
    let isZoomed: Bool
    let isSplit: Bool
    let isNonLeaderMirror: Bool
    let onFocus: () -> Void
    let onProcessExit: () -> Void
    let onCommandFinished: () -> Void
    let onAdaptiveBackgroundChange: (CGColor?) -> Void
    let onSplitRequest: (SplitDirection, SplitPosition) -> Void
    let onZoomRequest: () -> Void
    let onOpenFullPTY: () -> Void
    let onClose: () -> Void

    @State
    private var drawerHeight: CGFloat = AgentDesignTokens.inlinePTYDefaultHeight
    @State
    private var dragStartHeight: CGFloat?

    var body: some View {
        VStack(spacing: 0) {
            // Draggable top resize handle + chrome bar.
            VStack(spacing: 0) {
                Capsule()
                    .fill(MactermTheme.fgDim.opacity(0.5))
                    .frame(width: 34, height: 3.5)
                    .padding(.top, 5)
                    .padding(.bottom, 3)

                HStack(spacing: 8) {
                    Image(systemName: "terminal")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(reason == nil ? MactermTheme.fgMuted : MactermTheme.warning)

                    if let reason, !reason.isEmpty {
                        Text(verbatim: reason)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(MactermTheme.fg)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else {
                        Text("Live Terminal")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(MactermTheme.fg)
                    }

                    Spacer(minLength: 8)

                    Button {
                        onOpenFullPTY()
                    } label: {
                        Text("Full Terminal")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(MactermTheme.fgMuted)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(MactermTheme.surface, in: Capsule())
                    }
                    .buttonStyle(AgentCardButtonStyle())
                    .help(String(localized: "Switch to full raw terminal (⇧⌘M)"))

                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(MactermTheme.fgMuted)
                            .frame(width: 20, height: 20)
                            .background(MactermTheme.surface, in: Circle())
                    }
                    .buttonStyle(AgentCardButtonStyle())
                    .help(String(localized: "Hide terminal drawer (⇧⌘P)"))
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        let start = dragStartHeight ?? drawerHeight
                        if dragStartHeight == nil {
                            dragStartHeight = start
                        }
                        let proposed = start - value.translation.height
                        drawerHeight = min(
                            AgentDesignTokens.inlinePTYMaxHeight,
                            max(AgentDesignTokens.inlinePTYMinHeight, proposed)
                        )
                    }
                    .onEnded { _ in
                        dragStartHeight = nil
                    }
            )

            Rectangle()
                .fill(MactermTheme.border)
                .frame(height: 1)

            // Live interactive Ghostty surface — never hidden, receives focus immediately.
            TerminalSurface(
                pane: pane,
                focused: true,
                isZoomed: isZoomed,
                isSplit: isSplit,
                isNonLeaderMirror: isNonLeaderMirror,
                isHiddenInLayout: false,
                reattachTick: pane.surfaceReattachTick,
                onFocus: onFocus,
                onProcessExit: onProcessExit,
                onCommandFinished: onCommandFinished,
                onAdaptiveBackgroundChange: onAdaptiveBackgroundChange,
                onSplitRequest: onSplitRequest,
                onZoomRequest: onZoomRequest
            )
            .frame(height: drawerHeight)
            .clipped()
        }
        .background(MactermTheme.bg)
        .clipShape(RoundedRectangle(cornerRadius: AgentDesignTokens.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AgentDesignTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(reason == nil ? MactermTheme.border : MactermTheme.warning.opacity(0.45), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.28), radius: 14, x: 0, y: 4)
        .padding(.horizontal, AgentDesignTokens.horizontalInset)
        .onAppear { [weak pane] in
            if let pane, let view = pane.nsView {
                FocusRestoration.restoreFocus(to: pane.id, finder: { [weak pane] in pane }, in: view.window)
            }
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

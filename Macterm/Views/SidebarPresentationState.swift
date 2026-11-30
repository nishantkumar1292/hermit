import Foundation
import Observation

enum SidebarItem: Hashable {
    case project(UUID)
    case tab(projectID: UUID, tabID: UUID)
}

enum SidebarRenameTarget: Equatable {
    case project(UUID)
    case tab(UUID)
}

/// The initial values to open inline rename for one sidebar row.
struct SidebarRenameSeed: Equatable {
    let target: SidebarRenameTarget
    let text: String
    var originalCustomTitle: String?
}

/// Pure selection rules at the boundary between SwiftUI's sidebar `List` and
/// its backing `NSOutlineView`.
///
/// On macOS 26, SwiftUI's `OutlineListCoordinator` updates `NSOutlineView`
/// selection per available row (`selectRowIndexes(_:byExtendingSelection:)`
/// with `true` and `deselectRow(_:)`), so a previously selected row that is
/// scrolled out of view stays in `selectedRowIndexes` after a tab switch or a
/// new tab. In addition, `List(selection: Set<SidebarItem>)` leaves an
/// accidental multi-selection highlighted after focus returns to the terminal.
/// Keeping these rules here lets unit tests verify them without an
/// `NSOutlineView`.
enum SidebarSelectionReconciliation {
    struct ProjectSection: Equatable {
        let projectID: UUID
        let tabIDs: [UUID]
    }

    static func desiredSelection(activeProjectID: UUID?, activeTabID: UUID?) -> Set<SidebarItem> {
        guard let activeProjectID else { return [] }
        if let activeTabID {
            return [.tab(projectID: activeProjectID, tabID: activeTabID)]
        }
        return [.project(activeProjectID)]
    }

    /// The non-group rows that `SidebarContent`'s `List` renders, in visual
    /// outline order.
    static func visibleItems(
        pinnedTabIDs: [UUID],
        projects: [ProjectSection],
        expandedProjects: Set<UUID>,
        scratchTabIDs: [UUID],
        showsScratchRows: Bool
    ) -> [SidebarItem] {
        var items: [SidebarItem] = pinnedTabIDs.map {
            .tab(projectID: PinnedTabs.projectID, tabID: $0)
        }
        for section in projects {
            items.append(.project(section.projectID))
            guard expandedProjects.contains(section.projectID) else { continue }
            items.append(contentsOf: section.tabIDs.map {
                .tab(projectID: section.projectID, tabID: $0)
            })
        }
        if showsScratchRows {
            items.append(contentsOf: scratchTabIDs.map {
                .tab(projectID: ScratchTabs.projectID, tabID: $0)
            })
        }
        return items
    }

    /// The single `NSOutlineView` row index that must stay selected when
    /// SwiftUI holds a single selection. Returns nil for multi-selection,
    /// empty selection, collapsed rows, or transient row-count mismatches.
    static func targetOutlineRow(
        for selection: Set<SidebarItem>,
        visibleItems: [SidebarItem],
        nonGroupRows: [Int]
    ) -> Int? {
        guard selection.count == 1,
              let item = selection.first,
              nonGroupRows.count == visibleItems.count,
              let index = visibleItems.firstIndex(of: item)
        else { return nil }
        return nonGroupRows[index]
    }

    struct CollapseContext {
        let selectionCount: Int
        let outlineSelectedCount: Int
        let focusInSidebar: Bool
        let menuTrackingDepth: Int
        let hasAttachedSheet: Bool
        let isInteractive: Bool
    }

    /// Whether a multi-selection should collapse back to the single active row.
    ///
    /// Multi-selection exists for bulk actions while the user interacts with
    /// the sidebar or its context menu. Once focus leaves the sidebar (with no
    /// menu or confirmation sheet open), a lingering multi-selection leaves two
    /// or more rows highlighted in an unfocused sidebar.
    static func shouldCollapseToActive(_ context: CollapseContext) -> Bool {
        guard context.isInteractive,
              !context.focusInSidebar,
              context.menuTrackingDepth == 0,
              !context.hasAttachedSheet
        else { return false }
        return context.selectionCount > 1 || context.outlineSelectedCount > 1
    }
}

/// Transient UI state shared by every presentation of `SidebarContent`.
///
/// The native split-view sidebar remains mounted while the hover overlay shows
/// a second copy of the same content. Keeping this state on either view would
/// give the copies different selection state and two competing rename fields.
/// `MainWindow` tells each copy whether it is interactive; this shared state
/// makes them one logical sidebar without lifecycle arbitration. Which project
/// sections are open is not here: it is per window and persisted, so it lives
/// on `WindowState.expandedProjects`, which both copies read.
@MainActor @Observable
final class SidebarPresentationState {
    var selection: Set<SidebarItem> = []
    var scrollPosition: SidebarItem?
    var renameText = ""

    private(set) var renameTarget: SidebarRenameTarget?
    private(set) var originalCustomTitle: String?

    func beginRename(
        _ target: SidebarRenameTarget,
        text: String,
        originalCustomTitle: String? = nil
    ) {
        renameTarget = target
        renameText = text
        self.originalCustomTitle = originalCustomTitle
        // A rename opened by double-clicking an inactive row also switches to
        // it, and the pane that becomes focused asks for first responder on a
        // retry loop that can outlive this gesture. See the flag's own notes.
        FocusRestoration.isEditingInlineName = true
    }

    /// Starts inline rename for the single row reported by the sidebar list's
    /// `primaryAction` (double-click).
    ///
    /// Multi-selections and unresolved rows (such as unloaded pinned rows) are
    /// ignored. Triggering the row that already has an open rename field keeps
    /// the current draft intact.
    @discardableResult
    func beginPrimaryActionRename(
        for items: Set<SidebarItem>,
        resolve: (SidebarItem) -> SidebarRenameSeed?
    ) -> Bool {
        guard items.count == 1,
              let item = items.first,
              let seed = resolve(item),
              renameTarget != seed.target
        else { return false }
        beginRename(
            seed.target,
            text: seed.text,
            originalCustomTitle: seed.originalCustomTitle
        )
        return true
    }

    func isRenaming(_ target: SidebarRenameTarget) -> Bool {
        renameTarget == target
    }

    func completeRename(_ target: SidebarRenameTarget) -> (text: String, originalCustomTitle: String?)? {
        guard isRenaming(target) else { return nil }
        let result = (renameText, originalCustomTitle)
        clearRename()
        return result
    }

    func cancelRename(_ target: SidebarRenameTarget) -> Bool {
        guard isRenaming(target) else { return false }
        clearRename()
        return true
    }

    /// Drop any draft when a temporary overlay closes without being promoted.
    /// Promotion deliberately skips this so the native presentation can carry
    /// the same editor forward.
    func discardRename() {
        clearRename()
    }

    private func clearRename() {
        renameTarget = nil
        renameText = ""
        originalCustomTitle = nil
        FocusRestoration.isEditingInlineName = false
    }
}

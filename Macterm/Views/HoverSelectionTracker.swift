import AppKit

/// Separates pointer selection changes from keyboard selection changes in a list
/// that selects rows on hover and scrolls keyboard selection into view. Both the
/// command palette and the tab switcher use it.
///
/// Two rules apply. First, a hovered row must not scroll into view because it is
/// already under the pointer. Scrolling it would move the list under the cursor
/// onto another row, which would hover in turn. Second, a row that moves under a
/// stationary pointer is not a hover. That happens when a list opens under the
/// pointer, updates its rows, or scrolls under AppKit tracking areas.
///
/// The tracker records the current pointer location at initialization so a
/// stationary pointer cannot select a row when the list opens. It stores the
/// requested index by value rather than as a flag so a hover that changes
/// nothing cannot suppress the next keyboard step.
///
/// This type is a class instead of value state because hover handlers write to
/// it on every pointer move. A `@State` write would invalidate the list each
/// time. Hold one instance in `@State` for each view identity.
@MainActor
final class HoverSelectionTracker {
    private let mouseLocation: @MainActor () -> CGPoint
    private var pointerLocation: CGPoint
    private var hoverRequest: Int?

    /// Creates a tracker seeded with the current pointer location so a
    /// stationary pointer cannot steal the initial selection when the list
    /// opens.
    init(mouseLocation: @escaping @MainActor () -> CGPoint = { NSEvent.mouseLocation }) {
        self.mouseLocation = mouseLocation
        pointerLocation = mouseLocation()
    }

    /// Returns whether a hover over `index` must select it. Returns false when
    /// the pointer did not move since initialization or since the last hover, or
    /// when `index` is already `current`. Records an accepted request so
    /// `isHoverSelection` can identify the change that follows.
    func noteHover(over index: Int, current: Int) -> Bool {
        let location = mouseLocation()
        guard location != pointerLocation else { return false }
        pointerLocation = location
        guard index != current else { return false }
        hoverRequest = index
        return true
    }

    /// Returns whether a selection change to `index` came from hover, so the
    /// caller skips scrolling for it. Every check clears the stored request so a
    /// request that did not apply cannot suppress a later keyboard step.
    func isHoverSelection(_ index: Int) -> Bool {
        defer { hoverRequest = nil }
        return hoverRequest == index
    }
}

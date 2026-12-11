import CoreGraphics
@testable import Macterm
import Testing

@MainActor
struct HoverSelectionTrackerTests {
    @MainActor
    private final class PointerBox {
        var location: CGPoint

        init(_ location: CGPoint) {
            self.location = location
        }
    }

    @Test
    func stationary_pointer_on_open_does_not_steal_initial_selection() {
        let pointer = PointerBox(CGPoint(x: 200, y: 200))
        let tracker = HoverSelectionTracker(mouseLocation: { pointer.location })

        #expect(!tracker.noteHover(over: 5, current: 0))
        #expect(!tracker.isHoverSelection(5))
    }

    @Test
    func pointer_movement_selects_hovered_row_and_suppresses_scroll_once() {
        let pointer = PointerBox(CGPoint(x: 200, y: 200))
        let tracker = HoverSelectionTracker(mouseLocation: { pointer.location })

        pointer.location = CGPoint(x: 212, y: 240)
        #expect(tracker.noteHover(over: 3, current: 0))
        #expect(tracker.isHoverSelection(3))
        #expect(!tracker.isHoverSelection(3))
    }

    @Test
    func stationary_pointer_ignores_rows_that_scroll_or_filter_under_it() {
        let pointer = PointerBox(CGPoint(x: 200, y: 200))
        let tracker = HoverSelectionTracker(mouseLocation: { pointer.location })

        pointer.location = CGPoint(x: 210, y: 220)
        #expect(tracker.noteHover(over: 3, current: 0))
        #expect(tracker.isHoverSelection(3))

        // Content moved under the same pointer location without pointer motion.
        #expect(!tracker.noteHover(over: 2, current: 1))
        #expect(!tracker.isHoverSelection(2))
    }

    @Test
    func hovering_selected_row_records_pointer_without_arming_suppression() {
        let pointer = PointerBox(CGPoint(x: 100, y: 100))
        let tracker = HoverSelectionTracker(mouseLocation: { pointer.location })

        pointer.location = CGPoint(x: 150, y: 150)
        #expect(!tracker.noteHover(over: 0, current: 0))
        #expect(!tracker.isHoverSelection(0))

        // Pointer did not move again, so another row landing under it is ignored.
        #expect(!tracker.noteHover(over: 4, current: 1))
    }

    @Test
    func mismatching_selection_change_clears_pending_hover_request() {
        let pointer = PointerBox(CGPoint(x: 100, y: 100))
        let tracker = HoverSelectionTracker(mouseLocation: { pointer.location })

        pointer.location = CGPoint(x: 180, y: 260)
        #expect(tracker.noteHover(over: 3, current: 0))

        // Keyboard moved elsewhere before hover selection applied.
        #expect(!tracker.isHoverSelection(1))
        // Later keyboard move onto row 3 must not be suppressed by the stale request.
        #expect(!tracker.isHoverSelection(3))
    }
}

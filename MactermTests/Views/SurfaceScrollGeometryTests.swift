import CoreGraphics
@testable import Macterm
import Testing

/// Pure row↔pixel conversion used by `SurfaceScrollView` to bridge libghostty's
/// row-based scrollback geometry (Y-down) and AppKit's point-based clip view
/// (Y-up). UI behavior isn't unit-tested per the project's conventions, but
/// this inversion is the one piece of error-prone pure logic.
struct SurfaceScrollGeometryTests {
    private let cell: CGFloat = 20

    @Test
    func workspaceDividerMovesTheViewportWithoutReflowingTheAgent() {
        let narrow = CGRect(x: 150, y: 240, width: 400, height: 680)
        let wide = CGRect(x: 0, y: 240, width: 900, height: 680)
        #expect(SurfaceScrollView.preservedFrame(in: narrow, width: 720) == CGRect(x: 0, y: 240, width: 720, height: 680))
        #expect(SurfaceScrollView.preservedFrame(in: wide, width: 720) == CGRect(x: 90, y: 240, width: 720, height: 680))
    }

    @Test
    func agent_grid_preserves_padding_and_scroll_position_on_a_retina_display() {
        // 209 columns at 19 pixels, with 48 pixels of padding and 9 left over.
        let viewport = CGRect(x: 0, y: 731, width: 2014, height: 870)
        let frame = SurfaceScrollView.agentFrame(
            in: viewport, scale: 2, widthPx: 4028, columns: 209, cellWidthPx: 19
        )
        #expect(frame == CGRect(x: 422.5, y: 731, width: 1168.5, height: 870))
        // The next layout receives the new grid. Its width must stay fixed.
        let next = SurfaceScrollView.agentFrame(
            in: viewport, scale: 2, widthPx: 2337, columns: 120, cellWidthPx: 19
        )
        #expect(next == frame)
    }

    @Test
    func a_split_can_shrink_and_grow_while_the_agent_runs() {
        let narrow = CGRect(x: 0, y: 100, width: 800, height: 400)
        #expect(SurfaceScrollView.agentFrame(
            in: narrow, scale: 1, widthPx: 1620, columns: 160, cellWidthPx: 10
        ) == narrow)
        let wide = CGRect(x: 0, y: 100, width: 1800, height: 400)
        #expect(SurfaceScrollView.agentFrame(
            in: wide, scale: 1, widthPx: 800, columns: 78, cellWidthPx: 10
        ) == CGRect(x: 290, y: 100, width: 1220, height: 400))
        #expect(SurfaceScrollView.agentFrame(
            in: wide, scale: 1, widthPx: 0, columns: 0, cellWidthPx: 0
        ) == wide)
    }

    // MARK: - documentHeight

    @Test
    func document_height_is_the_scrollable_rows_plus_the_viewport() {
        // 100 rows, 24 on screen: 76 rows to travel through, and the clip
        // view's travel is documentHeight - viewportHeight.
        let height = SurfaceScrollView.documentHeight(total: 100, len: 24, cellHeight: cell, viewportHeight: 480)
        #expect(height == 76 * cell + 480)
        #expect(height - 480 == 76 * cell)
    }

    /// The viewport is not a whole number of rows — libghostty floors the
    /// grid and keeps the remainder as padding — and the travel has to stay
    /// exactly the scrollable rows anyway, or a drag to the bottom stops
    /// short of the last line by the padding.
    @Test
    func a_viewport_with_leftover_padding_still_travels_whole_rows() {
        let viewport: CGFloat = 489 // 24 rows plus 9pt of padding
        let height = SurfaceScrollView.documentHeight(
            total: 100, len: 24, cellHeight: cell, viewportHeight: viewport
        )
        #expect(height - viewport == 76 * cell)
        let row = SurfaceScrollView.rowFromOffset(
            visibleOriginY: 0, visibleHeight: viewport, documentHeight: height, cellHeight: cell
        )
        #expect(row == 76)
    }

    @Test
    func document_height_never_below_viewport() {
        // No scrollback (total == visible rows): document can't be shorter than
        // what's on screen, or there'd be a phantom scroll region.
        #expect(SurfaceScrollView.documentHeight(total: 24, len: 24, cellHeight: cell, viewportHeight: 600) == 600)
    }

    // MARK: - documentOffsetY (core → clip view)

    @Test
    func offset_at_bottom_is_zero() {
        // Viewport pinned to the bottom of history: offset = total - len.
        // total 100, len 24, offset 76 → 0 rows below → y == 0.
        #expect(SurfaceScrollView.documentOffsetY(total: 100, offset: 76, len: 24, cellHeight: cell) == 0)
    }

    @Test
    func offset_at_top_is_full_scrollback() {
        // Scrolled to the very top: offset 0. Rows below = 100 - 0 - 24 = 76.
        #expect(SurfaceScrollView.documentOffsetY(total: 100, offset: 0, len: 24, cellHeight: cell) == 76 * cell)
    }

    @Test
    func offset_in_middle() {
        // offset 40 → rows below = 100 - 40 - 24 = 36.
        #expect(SurfaceScrollView.documentOffsetY(total: 100, offset: 40, len: 24, cellHeight: cell) == 36 * cell)
    }

    @Test
    func offset_never_negative() {
        // Degenerate geometry (len momentarily exceeds remaining rows) clamps.
        #expect(SurfaceScrollView.documentOffsetY(total: 24, offset: 10, len: 24, cellHeight: cell) == 0)
    }

    // MARK: - rowFromOffset (clip view → core), inverse of documentOffsetY

    @Test
    func row_at_bottom_is_total_minus_len() {
        // documentHeight 2000, visible height 480 (24 rows), clip at bottom
        // (originY 0) → top visible row = (2000 - 0 - 480) / 20 = 76.
        let row = SurfaceScrollView.rowFromOffset(
            visibleOriginY: 0, visibleHeight: 480, documentHeight: 2000, cellHeight: cell
        )
        #expect(row == 76)
    }

    @Test
    func row_at_top_is_zero() {
        // Clip scrolled to the document top: originY = docHeight - visibleHeight.
        let row = SurfaceScrollView.rowFromOffset(
            visibleOriginY: 1520, visibleHeight: 480, documentHeight: 2000, cellHeight: cell
        )
        #expect(row == 0)
    }

    @Test
    func row_round_trips_with_offset() {
        // For a given core offset, documentOffsetY → rowFromOffset recovers it.
        let total: UInt64 = 100, len: UInt64 = 24, offset: UInt64 = 40
        let docHeight = SurfaceScrollView.documentHeight(
            total: total, len: len, cellHeight: cell, viewportHeight: CGFloat(len) * cell
        )
        let y = SurfaceScrollView.documentOffsetY(total: total, offset: offset, len: len, cellHeight: cell)
        let row = SurfaceScrollView.rowFromOffset(
            visibleOriginY: y, visibleHeight: CGFloat(len) * cell, documentHeight: docHeight, cellHeight: cell
        )
        #expect(row == Int(offset))
    }

    @Test
    func row_from_fractional_offset_uses_whole_lines() {
        // Scroller drags can land between cells, but the terminal core is
        // row-based, so fractional offsets choose the containing whole row.
        let row = SurfaceScrollView.rowFromOffset(
            visibleOriginY: 9, visibleHeight: 480, documentHeight: 2000, cellHeight: cell
        )
        #expect(row == 75)
    }

    @Test
    func row_never_negative() {
        let row = SurfaceScrollView.rowFromOffset(
            visibleOriginY: 9999, visibleHeight: 480, documentHeight: 2000, cellHeight: cell
        )
        #expect(row == 0)
    }
}

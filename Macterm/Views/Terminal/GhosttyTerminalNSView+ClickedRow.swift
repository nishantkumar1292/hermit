import AppKit
import GhosttyKit

extension GhosttyTerminalNSView {
    /// Read the row and its suffix without changing the selection. Ghostty
    /// counts cells, so wide characters before the click do not shift the hit.
    func clickedRow(at point: NSPoint) -> (row: String, suffix: String)? {
        guard let surface, let size = surfaceSize, size.columns > 0, size.rows > 0,
              let scale = window?.backingScaleFactor, size.cell_width_px > 0
        else { return nil }

        func read(row: UInt32, from start: UInt32, through end: UInt32) -> ghostty_text_s? {
            let range = ghostty_selection_s(
                top_left: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: start, y: row),
                bottom_right: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: end, y: row),
                rectangle: false
            )
            var text = ghostty_text_s()
            return ghostty_surface_read_text(surface, range, &text) ? text : nil
        }

        // The first cell gives us the left edge and the baseline. The IME
        // point gives us a row boundary, with the same padding and scale.
        guard var origin = read(row: 0, from: 0, through: 0) else { return nil }
        defer { ghostty_surface_free_text(surface, &origin) }
        var x = 0.0, y = 0.0, width = 0.0, height = 0.0
        ghostty_surface_ime_point(surface, &x, &y, &width, &height)
        guard height > 0, origin.tl_px_x >= 0, origin.tl_px_y >= 0 else { return nil }
        let top = y - (floor((y - origin.tl_px_y) / height) + 1) * height
        let column = floor((point.x - origin.tl_px_x) * scale / Double(size.cell_width_px))
        let row = floor((point.y - top) / height)
        guard column >= 0, column < Double(size.columns), row >= 0, row < Double(size.rows) else { return nil }

        let last = UInt32(size.columns - 1)
        guard var line = read(row: UInt32(row), from: 0, through: last) else { return nil }
        defer { ghostty_surface_free_text(surface, &line) }
        guard var suffix = read(row: UInt32(row), from: UInt32(column), through: last) else { return nil }
        defer { ghostty_surface_free_text(surface, &suffix) }
        guard let lineText = line.text, let suffixText = suffix.text else { return nil }
        return (String(cString: lineText), String(cString: suffixText))
    }
}

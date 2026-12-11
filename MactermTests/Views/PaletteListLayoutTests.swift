import CoreGraphics
@testable import Macterm
import SwiftUI
import Testing

@MainActor
struct PaletteListLayoutTests {
    private func item(
        id: String,
        title: String? = nil,
        subtitle: String? = nil,
        isEnabled: Bool = true,
        highlights: [Int] = []
    ) -> PaletteItem {
        PaletteItem(
            id: id,
            title: title ?? id,
            subtitle: subtitle,
            isEnabled: isEnabled,
            highlights: highlights,
            action: {}
        )
    }

    @Test
    func flatten_preserves_headers_section_indices_and_contiguous_flat_indices() {
        let sections = [
            PaletteSection(
                header: "Recent with Claude",
                items: [item(id: "open:/a"), item(id: "open:/b")]
            ),
            PaletteSection(
                header: "Git repos",
                items: [item(id: "open:/c"), item(id: "open:/d")]
            ),
            PaletteSection(
                header: nil,
                items: [item(id: "open-project:browse")]
            ),
        ]

        let rows = PaletteListLayout.flatten(sections)

        #expect(rows.map(\.id) == [
            .header(sectionIndex: 0, title: "Recent with Claude"),
            .item(index: 0, itemID: "open:/a"),
            .item(index: 1, itemID: "open:/b"),
            .header(sectionIndex: 1, title: "Git repos"),
            .item(index: 2, itemID: "open:/c"),
            .item(index: 3, itemID: "open:/d"),
            .item(index: 4, itemID: "open-project:browse"),
        ])
    }

    @Test
    func flatten_keeps_row_ids_unique_when_two_items_share_an_item_id() {
        let sections = [
            PaletteSection(header: nil, items: [item(id: "dup"), item(id: "dup")]),
        ]

        let rows = PaletteListLayout.flatten(sections)

        #expect(rows.map(\.id) == [
            .item(index: 0, itemID: "dup"),
            .item(index: 1, itemID: "dup"),
        ])
        #expect(Set(rows.map(\.id)).count == 2)
    }

    @Test
    func identity_resets_when_sections_collapse_or_rows_reorder() {
        let initial = PaletteListLayout.flatten([
            PaletteSection(header: "Recent with Claude", items: [item(id: "open:/recent")]),
            PaletteSection(header: "Git repos", items: [item(id: "open:/BranchDevOps"), item(id: "open:/BranchDevOps-txncap")]),
            PaletteSection(header: nil, items: [item(id: "open-project:browse")]),
        ])
        let filtered = PaletteListLayout.flatten([
            PaletteSection(
                header: nil,
                items: [item(id: "open:/BranchDevOps"), item(id: "open:/BranchDevOps-txncap"), item(id: "open-project:browse")]
            ),
        ])
        let reordered = PaletteListLayout.flatten([
            PaletteSection(
                header: nil,
                items: [item(id: "open:/BranchDevOps-txncap"), item(id: "open:/BranchDevOps"), item(id: "open-project:browse")]
            ),
        ])
        let renamedHeader = PaletteListLayout.flatten([
            PaletteSection(header: "~/dev/a", items: [item(id: "dir:/a")]),
        ])
        let nextHeader = PaletteListLayout.flatten([
            PaletteSection(header: "~/dev/b", items: [item(id: "dir:/a")]),
        ])

        #expect(PaletteListLayout.shouldResetListIdentity(previous: initial, next: filtered))
        #expect(PaletteListLayout.shouldResetListIdentity(previous: filtered, next: reordered))
        #expect(PaletteListLayout.shouldResetListIdentity(previous: renamedHeader, next: nextHeader))
    }

    @Test
    func identity_stays_stable_on_in_place_item_updates() {
        let before = PaletteListLayout.flatten([
            PaletteSection(
                header: "Commands",
                items: [
                    item(id: "cmd/a", subtitle: nil, isEnabled: true, highlights: []),
                    item(id: "cmd/b", subtitle: nil, isEnabled: true, highlights: []),
                ]
            ),
        ])
        let after = PaletteListLayout.flatten([
            PaletteSection(
                header: "Commands",
                items: [
                    item(id: "cmd/a", subtitle: "Unavailable", isEnabled: false, highlights: [0, 1]),
                    item(id: "cmd/b", subtitle: "Updated", isEnabled: true, highlights: [2]),
                ]
            ),
        ])

        #expect(!PaletteListLayout.shouldResetListIdentity(previous: before, next: after))
    }

    @Test
    func scroll_action_leaves_visible_rows_alone_including_edge_rows_at_list_padding() {
        let firstViewport = PaletteListLayout.ScrollViewport(
            itemCount: 7,
            rowFrame: 6 ... 54,
            viewportHeight: 340
        )
        let middleViewport = PaletteListLayout.ScrollViewport(
            itemCount: 7,
            rowFrame: 54 ... 102,
            viewportHeight: 340
        )
        let lastViewport = PaletteListLayout.ScrollViewport(
            itemCount: 7,
            rowFrame: 286 ... 334,
            viewportHeight: 340
        )

        #expect(PaletteListLayout.scrollAction(for: 0, from: 1, itemID: "r0", in: firstViewport) == .none)
        #expect(PaletteListLayout.scrollAction(for: 1, from: 0, itemID: "r1", in: middleViewport) == .none)
        #expect(PaletteListLayout.scrollAction(for: 6, from: 5, itemID: "r6", in: lastViewport) == .none)
    }

    @Test
    func scroll_action_scrolls_to_top_when_first_row_is_clipped_or_offscreen_above() {
        let clippedTop = PaletteListLayout.ScrollViewport(
            itemCount: 10,
            rowFrame: -8 ... 40,
            viewportHeight: 340
        )
        let offscreenAbove = PaletteListLayout.ScrollViewport(
            itemCount: 10,
            rowFrame: nil,
            viewportHeight: 340
        )
        let unmeasured = PaletteListLayout.ScrollViewport(
            itemCount: 10,
            rowFrame: nil,
            viewportHeight: 0
        )

        #expect(PaletteListLayout.scrollAction(for: 0, from: 1, itemID: "r0", in: clippedTop) == .top)
        #expect(PaletteListLayout.scrollAction(for: 0, from: 1, itemID: "r0", in: offscreenAbove) == .top)
        #expect(PaletteListLayout.scrollAction(for: 0, from: 1, itemID: "r0", in: unmeasured) == .top)
    }

    @Test
    func scroll_action_anchors_clipped_and_offscreen_rows_to_their_edge() {
        let clippedInteriorTop = PaletteListLayout.ScrollViewport(
            itemCount: 10,
            rowFrame: 2 ... 50,
            viewportHeight: 340
        )
        let clippedInteriorBottom = PaletteListLayout.ScrollViewport(
            itemCount: 10,
            rowFrame: 300 ... 348,
            viewportHeight: 340
        )
        let clippedLastBottom = PaletteListLayout.ScrollViewport(
            itemCount: 10,
            rowFrame: 310 ... 358,
            viewportHeight: 340
        )
        let offscreenBelow = PaletteListLayout.ScrollViewport(
            itemCount: 10,
            rowFrame: nil,
            viewportHeight: 340
        )

        #expect(
            PaletteListLayout.scrollAction(for: 2, from: 3, itemID: "r2", in: clippedInteriorTop)
                == .row(.item(index: 2, itemID: "r2"), anchor: UnitPoint(x: 0, y: 8 / 340))
        )
        #expect(
            PaletteListLayout.scrollAction(for: 5, from: 4, itemID: "r5", in: clippedInteriorBottom)
                == .row(.item(index: 5, itemID: "r5"), anchor: UnitPoint(x: 0, y: 1 - 8 / 340))
        )
        #expect(
            PaletteListLayout.scrollAction(for: 9, from: 8, itemID: "r9", in: clippedLastBottom)
                == .row(.item(index: 9, itemID: "r9"), anchor: UnitPoint(x: 0, y: 1 - 6 / 340))
        )
        #expect(
            PaletteListLayout.scrollAction(for: 8, from: 7, itemID: "r8", in: offscreenBelow)
                == .row(.item(index: 8, itemID: "r8"), anchor: UnitPoint(x: 0, y: 1 - 8 / 340))
        )
        #expect(
            PaletteListLayout.scrollAction(for: 10, from: 9, itemID: "r10", in: offscreenBelow) == .none
        )
    }
}

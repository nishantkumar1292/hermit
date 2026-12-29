import Foundation
@testable import Macterm
import Testing

@MainActor
struct AgentAnswerBlockTests {
    @Test
    func a_table_keeps_empty_cells_and_inline_styles_in_the_correct_columns() throws {
        let blocks = AgentAnswerBlock.parse("""
        | Runner | Time | Notes |
        | :--- | ---: | :---: |
        | Local | | A **long** note with `code` |
        | | | |
        | Hosted | 4 | A \\| B |

        After the table.
        """)
        try #require(blocks.count == 2)
        guard case let .table(table) = blocks[0] else {
            Issue.record("Expected a table.")
            return
        }
        #expect(table.columns.map(\.alignment) == [.left, .right, .center])
        #expect(table.rows.map { $0.map { String($0.characters) } } == [
            ["Runner", "Time", "Notes"],
            ["Local", "", "A long note with code"],
            ["", "", ""],
            ["Hosted", "4", "A | B"],
        ])
        #expect(table.rows[1][2].runs.contains { $0.inlinePresentationIntent == .code })
        for width in [CGFloat(300), 840] {
            let widths = table.widths(available: width)
            #expect(abs(widths.reduce(0, +) - width) < 0.01)
            #expect(widths[2] > widths[1])
        }
        #expect(table.widths(available: 150).reduce(0, +) > 150)
    }

    @Test
    func identical_tables_and_a_literal_code_block_stay_separate() throws {
        let table = "| A | B |\n| --- | --- |\n| 1 | 2 |"
        let blocks = AgentAnswerBlock.parse("\(table)\n\n\(table)\n\n```swift\n  **text**\n```")
        try #require(blocks.count == 3)
        guard case let .table(first) = blocks[0], case let .table(second) = blocks[1] else {
            Issue.record("Expected two tables.")
            return
        }
        #expect(first.rows.count == 2)
        #expect(second.rows.count == 2)
        #expect(blocks[2] == .code(language: "swift", source: "  **text**"))
    }

    @Test
    func list_items_keep_their_order_across_nested_lists() {
        let blocks = AgentAnswerBlock.parse("1. First\n   - Nested\n2. Second\n\n> Note")
        let markers = blocks.compactMap { block -> String? in
            guard case let .paragraph(_, marker, depth, quote) = block else { return nil }
            return "\(depth) \(marker ?? "")\(quote ? "quote" : "")"
        }
        #expect(markers == ["1 1.", "2 •", "1 2.", "0 quote"])
    }

    @Test
    func only_web_links_remain_active_and_images_keep_only_their_label() {
        let blocks = AgentAnswerBlock.parse("""
        [Docs](https://example.com/) [file](file:///tmp/test.command) [app](test://go)
        [credentials](https://user@example.com) ![diagram](https://example.com/image.png)
        """)
        guard case let .paragraph(text, _, _, _) = blocks.first else {
            Issue.record("Expected the link labels.")
            return
        }
        #expect(text.runs.compactMap { $0.link?.absoluteString } == ["https://example.com/"])
        #expect(text.runs.allSatisfy { $0.imageURL == nil })
        #expect(String(text.characters).contains("diagram"))
    }

    @Test
    func a_large_log_keeps_every_character_in_bounded_text_blocks() {
        let log = String(repeating: "界🦀 abc\n", count: 100_000) + String(repeating: "x", count: 9000)
        let chunks = AgentAnswerBlock.parse(log).compactMap { block -> String? in
            if case let .plain(text) = block { text } else { nil }
        }
        #expect(chunks.allSatisfy { $0.count <= 4096 })
        #expect(chunks.joined() == log)
    }
}

import Foundation
@testable import Macterm
import Testing

@MainActor
struct AgentAnswerBlockTests {
    @Test
    func the_outline_uses_standalone_bold_titles_without_promoting_lists_or_quotes() {
        let blocks = AgentAnswerBlock.parse("""
        # Status

        **Release steps**

        - **Build**
        - **Test** the app.

        > **Quoted text**

        **Note.** Check both builds.

        **\(String(repeating: "Long text ", count: 12))**

        ## Results
        """)
        let sections = AgentAnswerBlock.sections(in: blocks)
        #expect(sections.map(\.title) == ["Status", "Release steps", "Results"])
        #expect(sections.map(\.id) == [0, 1, 7])
    }

    @Test
    func plain_text_wraps_without_changing_the_source_or_the_default_for_code() throws {
        let draft = "  A long draft " + String(repeating: "with a link ", count: 30) + "\n    Second line."
        for tag in ["", "text", "txt", "PlainText", "plain", "plain-text", "python", "sh", "swift"] {
            let blocks = AgentAnswerBlock.parse("```\(tag)\n\(draft)\n```")
            let first = try #require(blocks.first)
            guard case let .code(language, source) = first else {
                Issue.record("Expected a fenced block.")
                return
            }
            #expect(source == draft)
            #expect(AgentAnswerBlock.wrapsByDefault(language) == !["python", "sh", "swift"].contains(tag))
        }
    }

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
            let widths = table.columnShares.map { AgentAnswerBlock.Table.width(available: width, count: 3, share: $0) }
            #expect(abs(widths.reduce(0, +) - width) < 0.01)
            #expect(widths[2] > widths[1])
        }
        #expect(AgentAnswerBlock.Table.width(available: 150, count: 3, share: 0.5) == 86)
    }

    @Test
    func the_reply_limits_layout_work_across_tables_and_paragraphs_without_losing_text() {
        let table = "| A | B | C | D |\n| --- | --- | --- | --- |\n| 1 | | | |\n\n"
        for text in [String(repeating: "Line\n\n", count: 600), String(repeating: table, count: 65)] {
            let chunks = AgentAnswerBlock.parse(text).compactMap { block -> String? in
                if case let .plain(source) = block { source } else { nil }
            }
            #expect(chunks.joined() == text)
        }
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

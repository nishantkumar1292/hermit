import Foundation

/// Foundation supplies the block structure and inline styles. A table cell can
/// span several style runs. Empty cells have no runs, so use the row and column
/// numbers from the parser instead of counting the runs.
enum AgentAnswerBlock: Equatable {
    case heading(level: Int, text: AttributedString)
    case paragraph(AttributedString, marker: String?, depth: Int, quote: Bool)
    case code(language: String?, source: String)
    case table(Table)
    case rule
    case plain(String)

    static func wrapsByDefault(_ language: String?) -> Bool {
        ["", "text", "txt", "plain", "plaintext", "plain-text"].contains(language?.lowercased() ?? "")
    }

    struct Section: Identifiable {
        let id: Int
        let title: String
        let symbol: String?
    }

    static func sections(in blocks: [Self]) -> [Section] {
        blocks.enumerated().compactMap { index, block in
            switch block {
            case let .heading(_, text):
                return Section(id: index, title: String(text.characters.prefix(80)), symbol: nil)
            case let .table(table):
                let names = (table.rows.first ?? []).map { String($0.characters) }.joined(separator: " / ")
                let title = names.isEmpty ? String(localized: "Table") : String(names.prefix(60))
                return Section(id: index, title: title, symbol: "tablecells")
            case let .code(language, _):
                if wrapsByDefault(language) {
                    return Section(id: index, title: String(localized: "Plain Text"), symbol: "doc.plaintext")
                }
                return Section(id: index, title: language ?? String(localized: "Code"), symbol: "chevron.left.forwardslash.chevron.right")
            default: return nil
            }
        }
    }

    struct Table: Equatable {
        let id: Int
        let columns: [PresentationIntent.TableColumn]
        var rows: [[AttributedString]] = []

        mutating func set(_ text: AttributedString, row: Int, column: Int) {
            while rows.count <= row {
                rows.append(Array(repeating: AttributedString(), count: columns.count))
            }
            rows[row][column] = text
        }

        /// Reserve a readable minimum for each column. Give long descriptions
        /// more room than short labels, but limit the effect of a single URL.
        var columnShares: [CGFloat] {
            let weights = columns.indices.map { column in
                CGFloat(rows.reduce(6) { max($0, $1[column].characters.prefix(42).count) })
            }
            let sum = weights.reduce(0, +)
            return weights.map { $0 / sum }
        }

        static func width(available: CGFloat, count: Int, share: CGFloat) -> CGFloat {
            let minimum: CGFloat = 86
            return minimum + max(0, available - CGFloat(count) * minimum) * share
        }
    }

    static func parse(_ source: String) -> [Self] {
        // Large logs stay selectable without a Markdown tree or one enormous text layout.
        guard source.utf8.count <= 96 * 1024, var text = try? AttributedString(markdown: source),
              !text.characters.isEmpty
        else { return plainBlocks(source) }
        text.imageURL = nil
        for (link, range) in text.runs[\.link] {
            guard let link else { continue }
            guard let scheme = link.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  link.user == nil, link.password == nil,
                  case .allow = UntrustedURL(link.absoluteString).decision
            else {
                text[range].link = nil
                continue
            }
        }

        var blocks: [Self] = []
        // Bound the number of selectable views across the entire reply, including empty cells.
        var remaining = 512
        var table: Table?
        var listed = Set<Int>()
        for (intent, range) in text.runs[\.presentationIntent] {
            let components = intent?.components ?? []
            let part = AttributedString(text[range])
            if case let .tableCell(column) = components.first?.kind {
                guard let container = components.dropFirst(2).first,
                      case let .table(columns) = container.kind
                else { return plainBlocks(source) }
                let row = if case let .tableRow(index) = components.dropFirst().first?.kind { index } else { 0 }
                guard columns.indices.contains(column), row >= 0 else { return plainBlocks(source) }
                if table?.id != container.identity {
                    if let table { blocks.append(.table(table)) }
                    table = Table(id: container.identity, columns: columns)
                }
                let newRows = max(0, row + 1 - (table?.rows.count ?? 0))
                guard newRows <= remaining / columns.count else { return plainBlocks(source) }
                remaining -= newRows * columns.count
                table?.set(part, row: row, column: column)
                continue
            }
            guard remaining > 0 else { return plainBlocks(source) }
            remaining -= 1
            if let current = table {
                blocks.append(.table(current))
                table = nil
            }
            switch components.first?.kind {
            case let .header(level):
                blocks.append(.heading(level: level, text: part))
            case let .codeBlock(language):
                // Do not copy the newline before the closing fence into a shell prompt.
                let code = String(part.characters)
                blocks.append(.code(language: language, source: code.hasSuffix("\n") ? String(code.dropLast()) : code))
            case .thematicBreak:
                blocks.append(.rule)
            default:
                var depth = 0
                var marker: String?
                for (index, component) in components.enumerated() {
                    guard case let .listItem(ordinal) = component.kind else { continue }
                    if depth == 0, listed.insert(component.identity).inserted {
                        marker = components.dropFirst(index + 1).first?.kind == .orderedList ? "\(ordinal)." : "•"
                    }
                    depth += 1
                }
                let quote = components.contains { $0.kind == .blockQuote }
                // Agents also use a short line in bold to start a section.
                if depth == 0, !quote, part.characters.count <= 96,
                   part.runs.allSatisfy({ $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
                {
                    blocks.append(.heading(level: 3, text: part))
                } else {
                    blocks.append(.paragraph(part, marker: marker, depth: depth, quote: quote))
                }
            }
        }
        if let table { blocks.append(.table(table)) }
        return blocks
    }

    private static func plainBlocks(_ source: String) -> [Self] {
        var blocks: [Self] = []
        var rest = source[...]
        while !rest.isEmpty {
            var part = rest.prefix(4096)
            if part.endIndex != rest.endIndex, let newline = part.lastIndex(of: "\n") {
                part = part[...newline]
            }
            blocks.append(.plain(String(part)))
            rest = rest[part.endIndex...]
        }
        return blocks
    }
}

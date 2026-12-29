import SwiftUI

/// Place an answer in the conversation's vertical scroll view. Only code and
/// wide tables scroll horizontally. Resizing the window does not parse the answer again.
struct AgentAnswerView: View {
    let text: String
    var scrollTo: ((Int) -> Void)?
    @State private var answer: (source: String, blocks: [AgentAnswerBlock])?

    var body: some View {
        // The lazy stack can keep invalidating selectable text as it estimates row heights.
        // The parser bounds this stack, so measure each block at its actual height.
        VStack(alignment: .leading, spacing: 0) {
            if let answer, text.hasPrefix(answer.source) {
                if let scrollTo {
                    let entries = answer.blocks.indices.filter { answer.blocks[$0].sectionTitle != nil }
                    if entries.count > 1 {
                        Menu("Contents", systemImage: "list.bullet") {
                            ForEach(entries, id: \.self) { index in
                                Button(answer.blocks[index].sectionTitle ?? "") { scrollTo(index) }
                            }
                        }
                        .menuStyle(.borderlessButton).fixedSize().padding(.bottom, 10)
                    }
                }
                ForEach(answer.blocks.indices, id: \.self) { index in
                    if scrollTo != nil {
                        block(answer.blocks[index], first: index == 0).id("block-\(index)")
                    } else {
                        block(answer.blocks[index], first: index == 0)
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .font(.system(size: 15))
        .foregroundStyle(MactermTheme.fg)
        .tint(MactermTheme.accent)
        .textSelection(.enabled)
        .lineLimit(nil)
        .task(id: text) {
            let blocks = await Self.parse(text)
            if !Task.isCancelled { answer = (text, blocks) }
        }
    }

    nonisolated private static func parse(_ source: String) async -> [AgentAnswerBlock] {
        AgentAnswerBlock.parse(source)
    }

    @ViewBuilder
    private func block(_ block: AgentAnswerBlock, first: Bool) -> some View {
        switch block {
        case let .heading(level, text):
            inline(text)
                .font(.system(size: level == 1 ? 22 : level == 2 ? 19 : 16, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.top, first ? 0 : 16)
        case let .paragraph(text, marker, depth, quote):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if depth > 0 {
                    Text(verbatim: marker ?? "")
                        .foregroundStyle(MactermTheme.fgMuted)
                        .frame(minWidth: 15, alignment: .trailing)
                }
                inline(text)
            }
            .padding(.leading, CGFloat(min(5, max(0, depth - 1))) * 16 + (quote ? 12 : 0))
            .overlay(alignment: .leading) {
                if quote { Capsule().fill(MactermTheme.border).frame(width: 3) }
            }
            .padding(.top, first ? 0 : depth > 0 ? 6 : 16)
        case let .code(language, source):
            AnswerCode(language: language, source: source)
                .padding(.top, first ? 0 : 12)
        case let .table(table):
            AnswerTable(table: table)
                .padding(.top, first ? 0 : 12)
        case .rule:
            Divider().padding(.top, first ? 0 : 14)
        case let .plain(source):
            Text(verbatim: source)
                .font(.terminal(size: 14))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private extension AgentAnswerBlock {
    var sectionTitle: String? {
        switch self {
        case let .heading(_, text): return String(text.characters.prefix(64))
        case let .table(table):
            let names = (table.rows.first ?? []).map { String($0.characters) }.joined(separator: " / ")
            return String(localized: "Table") + " · " + names.prefix(52)
        case let .code(language, source):
            return (language ?? String(localized: "Code")) + " · " + String(source.prefix(50)).components(separatedBy: .newlines)[0]
        default: return nil
        }
    }
}

@MainActor
private func inline(_ text: AttributedString) -> some View {
    var result = text
    for (intent, range) in text.runs[\.inlinePresentationIntent] where intent?.contains(.code) == true {
        result[range].font = .terminal(size: 14)
        result[range].backgroundColor = MactermTheme.surface
    }
    return Text(result)
        .lineSpacing(5)
        .fixedSize(horizontal: false, vertical: true)
}

private struct AnswerCode: View {
    let language: String?
    let source: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if let language {
                    Text(verbatim: language).lineLimit(1)
                } else {
                    Image(systemName: "chevron.left.forwardslash.chevron.right").accessibilityHidden(true)
                }
                Spacer()
                Button("Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(source, forType: .string)
                }
                .buttonStyle(.borderless)
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(2))
                    copied = false
                }
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(MactermTheme.fgMuted)
            ScrollView(.horizontal) {
                Text(verbatim: source)
                    .font(.terminal(size: 14))
                    .lineSpacing(2)
                    .fixedSize()
            }
        }
        .padding(12)
        .background(MactermTheme.surface, in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct AnswerTable: View {
    let table: AgentAnswerBlock.Table

    var body: some View {
        let shares = table.columnShares
        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(table.rows.indices, id: \.self) { row in
                    if row > 0 { Divider() }
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(table.columns.indices, id: \.self) { column in
                            let alignment = cellAlignment(table.columns[column].alignment)
                            inline(table.rows[row][column])
                                .multilineTextAlignment(alignment.text)
                                .padding(.horizontal, 9)
                                .containerRelativeFrame(.horizontal, alignment: alignment.frame) { width, _ in
                                    AgentAnswerBlock.Table.width(available: width, count: shares.count, share: shares[column])
                                }
                        }
                    }
                    .padding(.vertical, 8)
                    .font(.system(size: 15, weight: row == 0 ? .semibold : .regular))
                    .monospacedDigit()
                    .background(MactermTheme.surface.opacity(row == 0 ? 1 : 0))
                    .accessibilityAddTraits(row == 0 ? .isHeader : [])
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(MactermTheme.border))
    }

    private func cellAlignment(_ value: PresentationIntent.TableColumn.Alignment) -> (text: TextAlignment, frame: Alignment) {
        switch value {
        case .center: (.center, .center)
        case .right: (.trailing, .trailing)
        default: (.leading, .leading)
        }
    }
}

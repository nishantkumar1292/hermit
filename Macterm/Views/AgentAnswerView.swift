import SwiftUI

/// Keep the outline and the visible blocks on the same revision as output arrives.
struct AgentAnswer {
    let source: String
    let blocks: [AgentAnswerBlock]
    var sections: [AgentAnswerBlock.Section] { AgentAnswerBlock.sections(in: blocks) }

    static let empty = AgentAnswer(source: "", blocks: [])

    nonisolated static func read(_ text: String) async -> Self {
        AgentAnswer(source: text, blocks: AgentAnswerBlock.parse(text))
    }
}

struct AgentAnswerView: View {
    let text: String
    var size: CGFloat = 17
    var current: AgentAnswer?
    @State private var saved = AgentAnswer.empty

    var body: some View {
        let answer = current ?? saved
        // A lazy stack can invalidate its height estimates on every resize.
        // The parser limits the number of selectable blocks.
        VStack(alignment: .leading, spacing: 0) {
            if text.hasPrefix(answer.source), !answer.blocks.isEmpty {
                ForEach(answer.blocks.indices, id: \.self) { index in
                    let item = answer.blocks[index]
                    let previous = index > 0 ? answer.blocks[index - 1] : nil
                    let content = block(item).padding(.top, gap(before: item, after: previous))
                    if current != nil {
                        content.id("block-\(index)")
                    } else {
                        content
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .font(.system(size: size))
        .foregroundStyle(MactermTheme.fg)
        .tint(MactermTheme.accent)
        .textSelection(.enabled)
        .lineLimit(nil)
        .task(id: text) {
            guard current == nil else { return }
            let parsed = await AgentAnswer.read(text)
            if !Task.isCancelled { saved = parsed }
        }
    }

    private func gap(before block: AgentAnswerBlock, after previous: AgentAnswerBlock?) -> CGFloat {
        guard let previous else { return 0 }
        if case .heading = block { return 26 }
        if case .heading = previous { return 9 }
        if case let .paragraph(_, _, depth, _) = block, depth > 0 { return 9 }
        return 15
    }

    @ViewBuilder
    private func block(_ block: AgentAnswerBlock) -> some View {
        switch block {
        case let .heading(level, text):
            inline(text, size: size)
                .font(.system(size: size + (level == 1 ? 10 : level == 2 ? 6 : 3), weight: .semibold))
                .accessibilityAddTraits(.isHeader)
        case let .paragraph(text, marker, depth, quote):
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                if depth > 0 {
                    Text(verbatim: marker ?? "")
                        .foregroundStyle(MactermTheme.fgMuted)
                        .frame(minWidth: 15, alignment: .trailing)
                }
                inline(text, size: size)
            }
            .padding(.leading, CGFloat(min(5, max(0, depth - 1))) * 18 + (quote ? 15 : 0))
            .overlay(alignment: .leading) {
                if quote { Capsule().fill(MactermTheme.border).frame(width: 3) }
            }
        case let .code(language, source):
            AnswerCode(language: language, source: source, size: size)
        case let .table(table):
            AnswerTable(table: table, size: size - 1)
        case .rule:
            Divider()
        case let .plain(source):
            Text(verbatim: source)
                .font(.terminal(size: size - 2))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

@MainActor
private func inline(_ text: AttributedString, size: CGFloat) -> some View {
    var result = text
    for (intent, range) in text.runs[\.inlinePresentationIntent] where intent?.contains(.code) == true {
        result[range].font = .terminal(size: size - 2)
        result[range].backgroundColor = MactermTheme.surface
    }
    return Text(result)
        .lineSpacing(size * 0.32)
        .fixedSize(horizontal: false, vertical: true)
}

private struct AnswerCode: View {
    let language: String?
    let source: String
    let size: CGFloat
    @State private var wrapOverride: Bool?
    @State private var copied = false

    var body: some View {
        let plain = AgentAnswerBlock.wrapsByDefault(language)
        let wrapped = wrapOverride ?? plain
        let literal = Text(verbatim: source).font(.terminal(size: size - 2)).lineSpacing(3)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                if plain {
                    Label("Plain Text", systemImage: "doc.plaintext")
                } else if let language {
                    Text(verbatim: language).lineLimit(1)
                }
                Spacer(minLength: 0)
                Button {
                    wrapOverride = !wrapped
                } label: {
                    if wrapped {
                        Label("Show Original", systemImage: "arrow.left.and.right")
                    } else {
                        Label("Wrap Lines", systemImage: "arrow.turn.down.left")
                    }
                }
                .labelStyle(.iconOnly)
                .help(wrapped ? Text("Show Original") : Text("Wrap Lines"))
                Button("Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(source, forType: .string)
                }
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(2))
                    copied = false
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(MactermTheme.fgMuted)
            if wrapped {
                if plain {
                    Text(verbatim: source).font(.system(size: size - 1)).lineSpacing(6)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    literal.fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ScrollView(.horizontal) { literal.fixedSize() }
            }
        }
        .padding(16)
        .background(MactermTheme.hover, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(MactermTheme.border))
    }
}

private struct AnswerTable: View {
    let table: AgentAnswerBlock.Table
    let size: CGFloat

    var body: some View {
        let shares = table.columnShares
        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(table.rows.indices, id: \.self) { row in
                    if row > 0 { Divider() }
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(table.columns.indices, id: \.self) { column in
                            let alignment = cellAlignment(table.columns[column].alignment)
                            inline(table.rows[row][column], size: size)
                                .multilineTextAlignment(alignment.text)
                                .padding(.horizontal, 9)
                                .containerRelativeFrame(.horizontal, alignment: alignment.frame) { width, _ in
                                    AgentAnswerBlock.Table.width(available: width, count: shares.count, share: shares[column])
                                }
                        }
                    }
                    .padding(.vertical, 10)
                    .font(.system(size: size, weight: row == 0 ? .semibold : .regular))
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

import Foundation

/// Codex draws local document labels without an OSC 8 target. Match the
/// text around the click to a link in an assistant reply from this pane.
struct CodexDocumentLinks {
    private struct Link: Hashable {
        let paragraph: String
        let label: Range<Int>
        let destination: URL
    }

    private struct Source {
        let id: String
        let path: String
        let date: Date
    }

    private var links: Set<Link> = []
    private var source: Source?
    var isEmpty: Bool { links.isEmpty }

    static func load(threadID: String, previous: Self, home: String = ProjectPath.currentHome) -> Self {
        if let source = previous.source, source.id == threadID,
           (try? FileManager.default.attributesOfItem(atPath: source.path)[.modificationDate] as? Date) == source.date
        {
            return previous
        }
        let home = URL(fileURLWithPath: home).resolvingSymlinksInPath().path
        guard let thread = AgentConversation.codexThread(id: threadID, home: home + "/.codex"),
              let date = try? FileManager.default.attributesOfItem(atPath: thread.path)[.modificationDate] as? Date
        else { return Self() }
        guard let tail = AgentConversation.transcriptTail(path: thread.path) else { return Self() }
        var result = Self()
        result.source = Source(id: threadID, path: thread.path, date: date)
        let marker = Data("](".utf8)
        for line in tail.data.split(separator: 10).dropFirst(tail.partial ? 1 : 0) {
            guard line.contains(marker),
                  let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let message = AgentConversation.codexMessage(record),
                  message.role == "Assistant", let text = message.text
            else { continue }
            result.add(markdown: text, directory: thread.directory)
        }
        return result
    }

    mutating func add(markdown: String, directory: String) {
        guard markdown.contains("]("), let text = try? AttributedString(markdown: markdown) else { return }
        let base = URL(fileURLWithPath: directory, isDirectory: true)
        for (_, block) in text.runs[\.presentationIntent] {
            let paragraph = text[block]
            for (url, range) in paragraph.runs[\.link] {
                guard let url, !range.isEmpty else { continue }
                let target: URL
                if url.scheme == nil, url.host == nil {
                    guard directory.hasPrefix("/"), !url.absoluteString.hasPrefix("//"),
                          let resolved = URL(string: url.absoluteString, relativeTo: base)
                    else { continue }
                    target = resolved.absoluteURL
                } else {
                    target = url
                }
                let start = paragraph.characters.distance(from: block.lowerBound, to: range.lowerBound)
                let end = start + text[range].characters.count
                links.insert(Link(paragraph: String(paragraph.characters), label: start ..< end, destination: target))
            }
        }
    }

    /// A word in a prompt or in an unrelated sentence can also be a label.
    /// Match the whole visible line, including the text outside the label.
    func destination(row: String, suffix: String) -> URL? {
        guard !suffix.isEmpty, row.hasSuffix(suffix) else { return nil }
        let content = row.prefix { $0 != "│" }.drop(while: { $0 == " " || $0 == "•" })
        let line = content.trimmingCharacters(in: .whitespaces)
        let click = row.count - suffix.count - row.distance(from: row.startIndex, to: content.startIndex)
        guard !line.isEmpty, (0 ..< line.count).contains(click) else { return nil }
        var match: URL?
        for link in links {
            for range in link.paragraph.ranges(of: line) {
                let start = link.paragraph.distance(from: link.paragraph.startIndex, to: range.lowerBound)
                guard link.label.contains(start + click),
                      start == 0 || link.paragraph[link.paragraph.index(before: range.lowerBound)].isWhitespace,
                      range.upperBound == link.paragraph.endIndex || link.paragraph[range.upperBound].isWhitespace
                else { continue }
                if let match, match != link.destination { return nil }
                match = link.destination
            }
        }
        guard let match, match.isFileURL, match.host?.isEmpty != false,
              match.query == nil, match.fragment == nil,
              !match.path.hasPrefix("//"), match.path.hasPrefix("/"),
              UntrustedURL.escapingUnsafeCharacters(match.path) == match.path
        else { return nil }
        return match
    }

    /// Only a regular HTML file can replace the document viewer.
    /// Check the extension again after the link policy resolves symlinks.
    static func report(_ url: URL) -> URL? {
        let extensions = ["html", "htm"]
        guard extensions.contains(url.pathExtension.lowercased()),
              case let .allow(file) = UntrustedURL(url.absoluteString).decision,
              file.isFileURL, extensions.contains(file.pathExtension.lowercased()),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { return nil }
        return file
    }
}

import Foundation

/// Security and path-resolution policy for the `hermit-media://` URL scheme.
enum HermitMediaPolicy {
    static let scheme = "hermit-media"
    static let localHost = "local"
    /// Maximum single response chunk (4 MiB) when serving partial video/audio ranges.
    static let maxRangeChunkBytes: Int64 = 4 * 1024 * 1024

    struct ResolvedMediaFile: Equatable {
        var fileURL: URL
        var mimeType: String
        var fileSize: Int64
    }

    enum ValidationError: Error, Equatable {
        case invalidScheme
        case invalidHost
        case missingPath
        case nullByteInPath
        case pathOutsideAllowedRoots
        case deniedSensitivePath
        case notFound
        case notRegularFile
    }

    /// Relative subdirectories inside `$HOME` that are always allowed for local media rendering.
    static let defaultHomeAllowedSubdirectories: [String] = [
        ".gemini",
        ".codex",
        ".claude",
        "Desktop",
        "Documents",
        "Downloads",
        "Pictures",
        "Movies",
        "Music",
        "Developer",
        "dev",
        "Projects",
        "src",
        "code",
        "work",
    ]

    /// Sensitive subdirectories inside `$HOME` that must never be exposed to web views.
    static let deniedHomeSubdirectories: [String] = [
        ".ssh",
        ".aws",
        ".gnupg",
        ".kube",
        ".netrc",
        ".docker",
        ".config/gh",
        "Library/Keychains",
        "Library/Cookies",
        "Library/Mail",
        "Library/Messages",
    ]

    /// System temporary roots always allowed for generated plots, recordings, and artifacts.
    static var systemTempRoots: [String] {
        [
            "/tmp",
            "/private/tmp",
            NSTemporaryDirectory(),
        ]
    }

    /// Builds a `hermit-media://local?path=...` URL for a local path, resolving relative
    /// paths against `workingDirectory`.
    static func mediaURL(for rawPath: String, workingDirectory: String?, homeDirectory: String = NSHomeDirectory()) -> URL? {
        guard let normalized = normalizeLocalPath(rawPath, workingDirectory: workingDirectory, homeDirectory: homeDirectory) else {
            return nil
        }
        var components = URLComponents()
        components.scheme = scheme
        components.host = localHost
        components.queryItems = [URLQueryItem(name: "path", value: normalized)]
        return components.url
    }

    /// Expands `file://`, `~`, and relative segments into a standardized POSIX path.
    static func normalizeLocalPath(
        _ rawPath: String,
        workingDirectory: String?,
        homeDirectory: String = NSHomeDirectory()
    ) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }

        let candidate: String
        if trimmed.lowercased().hasPrefix("file://") {
            guard let url = URL(string: trimmed), url.isFileURL else { return nil }
            candidate = url.path
        } else if trimmed == "~" {
            candidate = homeDirectory
        } else if trimmed.hasPrefix("~/") {
            candidate = (homeDirectory as NSString).appendingPathComponent(String(trimmed.dropFirst(2)))
        } else if trimmed.hasPrefix("/") {
            candidate = trimmed
        } else if let workingDirectory, workingDirectory.hasPrefix("/") {
            candidate = (workingDirectory as NSString).appendingPathComponent(trimmed)
        } else {
            return nil
        }

        let standardized = URL(fileURLWithPath: candidate).standardizedFileURL.path
        guard standardized.hasPrefix("/") else { return nil }
        return standardized
    }

    /// Validates a `hermit-media://local?path=...` request against allowed roots and sensitive denials.
    static func validate(
        requestURL: URL,
        workingDirectory: String?,
        extraAllowedRoots: [String] = [],
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> Result<ResolvedMediaFile, ValidationError> {
        guard requestURL.scheme?.lowercased() == scheme else {
            return .failure(.invalidScheme)
        }
        guard requestURL.host?.lowercased() == localHost else {
            return .failure(.invalidHost)
        }
        guard let components = URLComponents(url: requestURL, resolvingAgainstBaseURL: false),
              let rawPath = components.queryItems?.first(where: { $0.name == "path" })?.value,
              !rawPath.isEmpty
        else {
            return .failure(.missingPath)
        }
        if rawPath.contains("\0") {
            return .failure(.nullByteInPath)
        }
        guard let normalized = normalizeLocalPath(rawPath, workingDirectory: workingDirectory, homeDirectory: homeDirectory) else {
            return .failure(.pathOutsideAllowedRoots)
        }

        let standardizedURL = URL(fileURLWithPath: normalized).standardizedFileURL
        let resolvedURL = standardizedURL.resolvingSymlinksInPath()

        let deniedRoots = Self.deniedRoots(homeDirectory: homeDirectory)
        if isPath(standardizedURL.path, insideAny: deniedRoots) || isPath(resolvedURL.path, insideAny: deniedRoots) {
            return .failure(.deniedSensitivePath)
        }

        let allowedRoots = Self.allowedRoots(
            workingDirectory: workingDirectory,
            extraAllowedRoots: extraAllowedRoots,
            homeDirectory: homeDirectory
        )
        guard isPath(standardizedURL.path, insideAny: allowedRoots),
              isPath(resolvedURL.path, insideAny: allowedRoots)
        else {
            return .failure(.pathOutsideAllowedRoots)
        }

        guard fileManager.fileExists(atPath: resolvedURL.path) else {
            return .failure(.notFound)
        }

        guard let attributes = try? fileManager.attributesOfItem(atPath: resolvedURL.path),
              let fileType = attributes[.type] as? FileAttributeType,
              fileType == .typeRegular
        else {
            return .failure(.notRegularFile)
        }

        let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let mimeType = MediaMIMEType.mimeType(forPath: resolvedURL.path)
        return .success(ResolvedMediaFile(fileURL: resolvedURL, mimeType: mimeType, fileSize: fileSize))
    }

    static func allowedRoots(
        workingDirectory: String?,
        extraAllowedRoots: [String] = [],
        homeDirectory: String = NSHomeDirectory()
    ) -> [String] {
        var rawRoots = systemTempRoots
        if let workingDirectory, workingDirectory.hasPrefix("/") {
            rawRoots.append(workingDirectory)
        }
        rawRoots.append(contentsOf: extraAllowedRoots.filter { $0.hasPrefix("/") })
        for sub in defaultHomeAllowedSubdirectories {
            rawRoots.append((homeDirectory as NSString).appendingPathComponent(sub))
        }

        var canonicalRoots: [String] = []
        var seen: Set<String> = []
        for root in rawRoots {
            let standardized = URL(fileURLWithPath: root).standardizedFileURL.path
            let resolved = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath().path
            for path in [standardized, resolved] where !path.isEmpty && seen.insert(path).inserted {
                canonicalRoots.append(path)
            }
        }
        return canonicalRoots
    }

    static func deniedRoots(homeDirectory: String = NSHomeDirectory()) -> [String] {
        var roots: [String] = [
            "/etc",
            "/private/etc",
            "/System",
        ]
        for sub in deniedHomeSubdirectories {
            let full = (homeDirectory as NSString).appendingPathComponent(sub)
            roots.append(URL(fileURLWithPath: full).standardizedFileURL.path)
            roots.append(URL(fileURLWithPath: full).standardizedFileURL.resolvingSymlinksInPath().path)
        }
        return roots
    }

    static func isPath(_ path: String, insideAny roots: [String]) -> Bool {
        roots.contains { root in
            let cleanRoot = root.hasSuffix("/") && root.count > 1 ? String(root.dropLast()) : root
            return path == cleanRoot || path.hasPrefix(cleanRoot + "/")
        }
    }
}

/// HTTP `Range` header parser for media streaming and scrubbing.
enum ByteRangeParser {
    struct ByteRange: Equatable {
        var start: Int64
        var end: Int64

        var length: Int64 { end - start + 1 }
    }

    enum Result: Equatable {
        case full
        case partial(ByteRange)
        case unsatisfiable
    }

    static func parse(header: String?, fileSize: Int64, maxChunkBytes: Int64 = HermitMediaPolicy.maxRangeChunkBytes) -> Result {
        guard let header = header?.trimmingCharacters(in: .whitespacesAndNewlines), !header.isEmpty else {
            return .full
        }
        guard fileSize > 0 else { return .unsatisfiable }
        guard header.lowercased().hasPrefix("bytes=") else { return .unsatisfiable }

        let spec = String(header.dropFirst("bytes=".count))
        // Multi-range requests are collapsed to the first valid byte range.
        let firstRange = spec.split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
        let parts = firstRange.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return .unsatisfiable }

        let startPart = parts[0].trimmingCharacters(in: .whitespaces)
        let endPart = parts[1].trimmingCharacters(in: .whitespaces)

        let start: Int64
        let rawEnd: Int64
        if startPart.isEmpty {
            // Suffix range: `bytes=-500` means last 500 bytes.
            guard let suffixLength = Int64(endPart), suffixLength > 0 else { return .unsatisfiable }
            start = max(0, fileSize - suffixLength)
            rawEnd = fileSize - 1
        } else {
            guard let parsedStart = Int64(startPart), parsedStart >= 0, parsedStart < fileSize else {
                return .unsatisfiable
            }
            start = parsedStart
            if endPart.isEmpty {
                rawEnd = fileSize - 1
            } else {
                guard let parsedEnd = Int64(endPart), parsedEnd >= start else {
                    return .unsatisfiable
                }
                rawEnd = min(parsedEnd, fileSize - 1)
            }
        }

        let cappedEnd = maxChunkBytes > 0 ? min(rawEnd, start + maxChunkBytes - 1) : rawEnd
        return .partial(ByteRange(start: start, end: cappedEnd))
    }
}

/// Extension-to-MIME lookup for local media and preview assets.
enum MediaMIMEType {
    private static let table: [String: String] = [
        // Images
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "gif": "image/gif",
        "webp": "image/webp",
        "avif": "image/avif",
        "svg": "image/svg+xml",
        "ico": "image/x-icon",
        "bmp": "image/bmp",
        "tif": "image/tiff",
        "tiff": "image/tiff",
        "heic": "image/heic",
        // Video
        "mp4": "video/mp4",
        "m4v": "video/x-m4v",
        "mov": "video/quicktime",
        "webm": "video/webm",
        "ogv": "video/ogg",
        "mkv": "video/x-matroska",
        // Audio
        "mp3": "audio/mpeg",
        "m4a": "audio/mp4",
        "wav": "audio/wav",
        "ogg": "audio/ogg",
        "oga": "audio/ogg",
        "flac": "audio/flac",
        "aac": "audio/aac",
        "opus": "audio/opus",
        "aif": "audio/aiff",
        "aiff": "audio/aiff",
        // Documents & Web
        "pdf": "application/pdf",
        "html": "text/html; charset=utf-8",
        "htm": "text/html; charset=utf-8",
        "css": "text/css; charset=utf-8",
        "js": "application/javascript; charset=utf-8",
        "json": "application/json; charset=utf-8",
        "txt": "text/plain; charset=utf-8",
        "md": "text/markdown; charset=utf-8",
    ]

    static func mimeType(forPath path: String) -> String {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return table[ext] ?? "application/octet-stream"
    }

    static func mediaKind(forPath path: String) -> CanvasMediaKind {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        switch ext {
        case "png",
             "jpg",
             "jpeg",
             "gif",
             "webp",
             "avif",
             "svg",
             "ico",
             "bmp",
             "tif",
             "tiff",
             "heic":
            return .image
        case "mp4",
             "m4v",
             "mov",
             "webm",
             "ogv",
             "mkv":
            return .video
        case "mp3",
             "m4a",
             "wav",
             "ogg",
             "oga",
             "flac",
             "aac",
             "opus",
             "aif",
             "aiff":
            return .audio
        case "pdf":
            return .pdf
        case "html",
             "htm":
            return .html
        case "md",
             "markdown",
             "txt",
             "rst",
             "json",
             "yaml",
             "yml":
            return .document
        default:
            return .other
        }
    }
}

/// Classifies clicked links in the rich canvas for routing to Hermit's editor,
/// QuickLook, or the system browser.
enum CanvasLinkTarget: Equatable {
    case externalWeb(URL)
    case localFile(FileLink)
    case mediaFile(path: String, kind: CanvasMediaKind)
}

enum CanvasLinkRouter {
    static func classify(
        url: String?,
        filePath: String?,
        line: Int?,
        column: Int?,
        workingDirectory: String?,
        homeDirectory: String = NSHomeDirectory()
    ) -> CanvasLinkTarget? {
        if let filePath, !filePath.isEmpty {
            let parsed = FileLink.parse(filePath) ?? FileLink(path: filePath)
            var resolved = parsed.resolved(against: workingDirectory)
            if let line, line > 0 {
                resolved.line = line
            }
            if let column, column > 0 {
                resolved.column = column
            }
            return classifyResolvedFile(resolved)
        }

        guard let rawURL = url?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty else {
            return nil
        }

        if rawURL.lowercased().hasPrefix("http://") || rawURL.lowercased().hasPrefix("https://")
            || rawURL.lowercased().hasPrefix("mailto:")
        {
            guard let parsedURL = URL(string: rawURL) else { return nil }
            return .externalWeb(parsedURL)
        }

        if rawURL.lowercased().hasPrefix("file://") {
            let strippedLine = extractFileURLWithLine(rawURL)
            if let path = HermitMediaPolicy.normalizeLocalPath(
                strippedLine.baseURL,
                workingDirectory: workingDirectory,
                homeDirectory: homeDirectory
            ) {
                let link = FileLink(path: path, line: line ?? strippedLine.line, column: column ?? strippedLine.column)
                return classifyResolvedFile(link)
            }
            return nil
        }

        if let parsed = FileLink.parse(rawURL) {
            var resolved = parsed.resolved(against: workingDirectory)
            if let line, line > 0 {
                resolved.line = line
            }
            if let column, column > 0 {
                resolved.column = column
            }
            return classifyResolvedFile(resolved)
        }

        return nil
    }

    private static func classifyResolvedFile(_ link: FileLink) -> CanvasLinkTarget {
        let kind = MediaMIMEType.mediaKind(forPath: link.path)
        switch kind {
        case .image,
             .video,
             .audio,
             .pdf:
            if link.line == nil {
                return .mediaFile(path: link.path, kind: kind)
            }
            return .localFile(link)
        case .html,
             .document,
             .other:
            return .localFile(link)
        }
    }

    private struct ParsedFileURL {
        var baseURL: String
        var line: Int?
        var column: Int?
    }

    private static func extractFileURLWithLine(_ rawURL: String) -> ParsedFileURL {
        // Handle `#L123`, `#L123-L145`, or `:42:7` suffixes on `file://` links.
        if let hashIndex = rawURL.firstIndex(of: "#") {
            let base = String(rawURL[..<hashIndex])
            let fragment = String(rawURL[rawURL.index(after: hashIndex)...])
            if let match = fragment.firstMatch(of: #/^L(\d+)(?:-L\d+)?$/#) {
                return ParsedFileURL(baseURL: base, line: Int(match.output.1), column: nil)
            }
            return ParsedFileURL(baseURL: base, line: nil, column: nil)
        }
        if let match = rawURL.firstMatch(of: #/:(\d+)(?::(\d+))?$/#) {
            let base = String(rawURL[..<match.range.lowerBound])
            let line = Int(match.output.1)
            let column = match.output.2.flatMap { Int($0) }
            return ParsedFileURL(baseURL: base, line: line == 0 ? nil : line, column: column)
        }
        return ParsedFileURL(baseURL: rawURL, line: nil, column: nil)
    }
}

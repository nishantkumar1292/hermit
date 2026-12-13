import Foundation
@testable import Macterm
import Testing

struct HermitMediaPolicyTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hermit-media-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test
    func allows_regular_file_inside_working_directory() throws {
        let workspace = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let imageURL = workspace.appendingPathComponent("chart.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imageURL)

        let requestURL = try #require(
            HermitMediaPolicy.mediaURL(for: "chart.png", workingDirectory: workspace.path)
        )
        let result = HermitMediaPolicy.validate(
            requestURL: requestURL,
            workingDirectory: workspace.path
        )

        let resolved = try result.get()
        #expect(resolved.fileURL.standardizedFileURL.path == imageURL.resolvingSymlinksInPath().path)
        #expect(resolved.mimeType == "image/png")
        #expect(resolved.fileSize == 4)
    }

    @Test
    func rejects_path_traversal_outside_allowed_roots() throws {
        let workspace = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let requestURL = try #require(
            HermitMediaPolicy.mediaURL(for: "../../../../../../../../../etc/hosts", workingDirectory: workspace.path)
        )
        let result = HermitMediaPolicy.validate(
            requestURL: requestURL,
            workingDirectory: workspace.path
        )

        #expect(result == .failure(.deniedSensitivePath))

        let outsideURL = try #require(
            HermitMediaPolicy.mediaURL(for: "../../../../outside.png", workingDirectory: workspace.path)
        )
        let outsideResult = HermitMediaPolicy.validate(
            requestURL: outsideURL,
            workingDirectory: workspace.path
        )
        #expect(outsideResult == .failure(.pathOutsideAllowedRoots))
    }

    @Test
    func rejects_symlink_escaping_workspace_to_sensitive_file() throws {
        let workspace = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let linkURL = workspace.appendingPathComponent("escape.png")
        try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: "/etc/hosts")

        let requestURL = try #require(
            HermitMediaPolicy.mediaURL(for: linkURL.path, workingDirectory: workspace.path)
        )
        let result = HermitMediaPolicy.validate(
            requestURL: requestURL,
            workingDirectory: workspace.path
        )

        #expect(result == .failure(.deniedSensitivePath))
    }

    @Test
    func rejects_sensitive_home_directories_even_when_file_exists() throws {
        let fakeHome = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: fakeHome) }

        let sshDir = fakeHome.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        let keyFile = sshDir.appendingPathComponent("id_ed25519")
        try Data("secret".utf8).write(to: keyFile)

        let requestURL = try #require(
            HermitMediaPolicy.mediaURL(for: "~/.ssh/id_ed25519", workingDirectory: fakeHome.path, homeDirectory: fakeHome.path)
        )
        let result = HermitMediaPolicy.validate(
            requestURL: requestURL,
            workingDirectory: fakeHome.path,
            homeDirectory: fakeHome.path
        )

        #expect(result == .failure(.deniedSensitivePath))
    }

    @Test
    func allows_agent_home_artifact_directories() throws {
        let fakeHome = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: fakeHome) }

        let geminiDir = fakeHome.appendingPathComponent(".gemini/artifacts", isDirectory: true)
        try FileManager.default.createDirectory(at: geminiDir, withIntermediateDirectories: true)
        let recording = geminiDir.appendingPathComponent("demo.mp4")
        try Data(repeating: 0x00, count: 64).write(to: recording)

        let requestURL = try #require(
            HermitMediaPolicy.mediaURL(
                for: "~/.gemini/artifacts/demo.mp4",
                workingDirectory: nil,
                homeDirectory: fakeHome.path
            )
        )
        let result = HermitMediaPolicy.validate(
            requestURL: requestURL,
            workingDirectory: nil,
            homeDirectory: fakeHome.path
        )

        let resolved = try result.get()
        #expect(resolved.mimeType == "video/mp4")
        #expect(resolved.fileSize == 64)
    }

    @Test
    func rejects_invalid_scheme_host_missing_path_and_directories() throws {
        let workspace = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let badScheme = try #require(URL(string: "https://local?path=/tmp/a.png"))
        #expect(HermitMediaPolicy.validate(requestURL: badScheme, workingDirectory: workspace.path) == .failure(.invalidScheme))

        let badHost = try #require(URL(string: "hermit-media://remote?path=/tmp/a.png"))
        #expect(HermitMediaPolicy.validate(requestURL: badHost, workingDirectory: workspace.path) == .failure(.invalidHost))

        let missingPath = try #require(URL(string: "hermit-media://local"))
        #expect(HermitMediaPolicy.validate(requestURL: missingPath, workingDirectory: workspace.path) == .failure(.missingPath))

        let dirURL = try #require(HermitMediaPolicy.mediaURL(for: workspace.path, workingDirectory: workspace.path))
        #expect(HermitMediaPolicy.validate(requestURL: dirURL, workingDirectory: workspace.path) == .failure(.notRegularFile))
    }

    // MARK: - Byte Range Parsing

    @Test
    func parses_http_byte_ranges_for_media_scrubbing() {
        #expect(ByteRangeParser.parse(header: nil, fileSize: 1000) == .full)
        #expect(ByteRangeParser.parse(header: "", fileSize: 1000) == .full)

        #expect(
            ByteRangeParser.parse(header: "bytes=0-1", fileSize: 1000)
                == .partial(ByteRangeParser.ByteRange(start: 0, end: 1))
        )
        #expect(
            ByteRangeParser.parse(header: "bytes=500-999", fileSize: 1000)
                == .partial(ByteRangeParser.ByteRange(start: 500, end: 999))
        )
        #expect(
            ByteRangeParser.parse(header: "bytes=500-", fileSize: 1000)
                == .partial(ByteRangeParser.ByteRange(start: 500, end: 999))
        )
        #expect(
            ByteRangeParser.parse(header: "bytes=-200", fileSize: 1000)
                == .partial(ByteRangeParser.ByteRange(start: 800, end: 999))
        )
        // Clamps oversized open-ended ranges to chunk limit.
        #expect(
            ByteRangeParser.parse(header: "bytes=0-", fileSize: 20_000_000, maxChunkBytes: 1024)
                == .partial(ByteRangeParser.ByteRange(start: 0, end: 1023))
        )
        // Rejects invalid or out-of-bounds ranges.
        #expect(ByteRangeParser.parse(header: "bytes=1000-", fileSize: 1000) == .unsatisfiable)
        #expect(ByteRangeParser.parse(header: "bytes=200-100", fileSize: 1000) == .unsatisfiable)
        #expect(ByteRangeParser.parse(header: "items=0-10", fileSize: 1000) == .unsatisfiable)
    }

    // MARK: - MIME & Link Classification

    @Test
    func resolves_mime_types_and_media_kinds() {
        #expect(MediaMIMEType.mimeType(forPath: "/a/demo.mov") == "video/quicktime")
        #expect(MediaMIMEType.mediaKind(forPath: "/a/demo.mov") == .video)
        #expect(MediaMIMEType.mimeType(forPath: "/a/clip.wav") == "audio/wav")
        #expect(MediaMIMEType.mediaKind(forPath: "/a/clip.wav") == .audio)
        #expect(MediaMIMEType.mimeType(forPath: "/a/spec.pdf") == "application/pdf")
        #expect(MediaMIMEType.mediaKind(forPath: "/a/spec.pdf") == .pdf)
        #expect(MediaMIMEType.mimeType(forPath: "/a/photo.webp") == "image/webp")
        #expect(MediaMIMEType.mediaKind(forPath: "/a/photo.webp") == .image)
        #expect(MediaMIMEType.mediaKind(forPath: "/a/notes.md") == .document)
        #expect(MediaMIMEType.mediaKind(forPath: "/a/spec.json") == .document)
    }

    @Test
    func classifies_clicked_links_into_web_editor_and_media_targets() throws {
        let web = CanvasLinkRouter.classify(
            url: "https://example.com/docs",
            filePath: nil,
            line: nil,
            column: nil,
            workingDirectory: "/repo"
        )
        let expectedWeb = try #require(URL(string: "https://example.com/docs"))
        #expect(web == .externalWeb(expectedWeb))

        let fileHash = CanvasLinkRouter.classify(
            url: "file:///repo/Sources/App.swift#L42-L55",
            filePath: nil,
            line: nil,
            column: nil,
            workingDirectory: "/repo"
        )
        #expect(fileHash == .localFile(FileLink(path: "/repo/Sources/App.swift", line: 42, column: nil)))

        let relFile = CanvasLinkRouter.classify(
            url: nil,
            filePath: "Macterm/Agent/Canvas/AgentCanvasWebView.swift:18:4",
            line: nil,
            column: nil,
            workingDirectory: "/repo"
        )
        #expect(relFile == .localFile(FileLink(path: "/repo/Macterm/Agent/Canvas/AgentCanvasWebView.swift", line: 18, column: 4)))

        let media = CanvasLinkRouter.classify(
            url: "file:///tmp/demo.mp4",
            filePath: nil,
            line: nil,
            column: nil,
            workingDirectory: "/repo"
        )
        #expect(media == .mediaFile(path: "/tmp/demo.mp4", kind: .video))
    }
}

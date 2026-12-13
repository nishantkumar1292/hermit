import Foundation
import os
import WebKit

private let logger = Logger(subsystem: appBundleID, category: "HermitMediaSchemeHandler")

/// Serves validated local media files over `hermit-media://local?path=...`
/// with full HTTP `Range` support for video and audio scrubbing.
@MainActor
final class HermitMediaSchemeHandler: NSObject, WKURLSchemeHandler {
    var workingDirectory: String?
    var extraAllowedRoots: [String] = []

    /// Active tasks keyed by identity so stopped tasks never receive callbacks.
    private var activeTasks: [ObjectIdentifier: any WKURLSchemeTask] = [:]

    init(workingDirectory: String? = nil, extraAllowedRoots: [String] = []) {
        self.workingDirectory = workingDirectory
        self.extraAllowedRoots = extraAllowedRoots
        super.init()
    }

    func webView(_: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask)
        activeTasks[taskID] = urlSchemeTask

        guard let requestURL = urlSchemeTask.request.url else {
            if let fallbackURL = URL(string: "hermit-media://local") {
                finishWithStatus(400, for: taskID, url: fallbackURL)
            } else if let task = activeTasks.removeValue(forKey: taskID) {
                task.didFailWithError(URLError(.badURL))
            }
            return
        }

        let validation = HermitMediaPolicy.validate(
            requestURL: requestURL,
            workingDirectory: workingDirectory,
            extraAllowedRoots: extraAllowedRoots
        )

        switch validation {
        case let .failure(error):
            let statusCode = Self.httpStatus(for: error)
            logger.warning(
                """
                media request denied (\(statusCode, privacy: .public), \
                \(String(describing: error), privacy: .public)): \(requestURL.absoluteString, privacy: .public)
                """
            )
            finishWithStatus(statusCode, for: taskID, url: requestURL)
        case let .success(resolved):
            serve(resolved: resolved, request: urlSchemeTask.request, requestURL: requestURL, taskID: taskID)
        }
    }

    func webView(_: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask)
        activeTasks.removeValue(forKey: taskID)
    }

    private func serve(
        resolved: HermitMediaPolicy.ResolvedMediaFile,
        request: URLRequest,
        requestURL: URL,
        taskID: ObjectIdentifier
    ) {
        let rangeHeader = request.value(forHTTPHeaderField: "Range")
        let rangeResult = ByteRangeParser.parse(header: rangeHeader, fileSize: resolved.fileSize)

        let offset: Int64
        let length: Int64
        let statusCode: Int
        var headers: [String: String] = [
            "Content-Type": resolved.mimeType,
            "Accept-Ranges": "bytes",
            "Cache-Control": "no-store",
            "Access-Control-Allow-Origin": "*",
            "X-Content-Type-Options": "nosniff",
        ]

        switch rangeResult {
        case .unsatisfiable:
            headers["Content-Range"] = "bytes */\(resolved.fileSize)"
            headers["Content-Length"] = "0"
            finishWithResponse(
                statusCode: 416,
                headers: headers,
                data: Data(),
                for: taskID,
                url: requestURL
            )
            return
        case .full:
            offset = 0
            length = resolved.fileSize
            statusCode = 200
            headers["Content-Length"] = String(length)
        case let .partial(range):
            offset = range.start
            length = range.length
            statusCode = 206
            headers["Content-Range"] = "bytes \(range.start)-\(range.end)/\(resolved.fileSize)"
            headers["Content-Length"] = String(length)
        }

        let fileURL = resolved.fileURL
        let finalHeaders = headers
        let readTask = Task.detached(priority: .userInitiated) { () throws -> Data in
            try Self.readSlice(fileURL: fileURL, offset: offset, length: length)
        }

        Task { @MainActor [weak self] in
            do {
                let data = try await readTask.value
                guard let self else { return }
                self.finishWithResponse(
                    statusCode: statusCode,
                    headers: finalHeaders,
                    data: data,
                    for: taskID,
                    url: requestURL
                )
            } catch {
                guard let self, let task = self.activeTasks.removeValue(forKey: taskID) else { return }
                logger.error(
                    "media read failed for \(fileURL.path, privacy: .public): \(EnglishErrorText.describe(error), privacy: .public)"
                )
                task.didFailWithError(error)
            }
        }
    }

    private func finishWithStatus(_ statusCode: Int, for taskID: ObjectIdentifier, url: URL) {
        let headers = [
            "Content-Type": "text/plain; charset=utf-8",
            "Content-Length": "0",
            "Cache-Control": "no-store",
        ]
        finishWithResponse(statusCode: statusCode, headers: headers, data: Data(), for: taskID, url: url)
    }

    private func finishWithResponse(
        statusCode: Int,
        headers: [String: String],
        data: Data,
        for taskID: ObjectIdentifier,
        url: URL
    ) {
        guard let task = activeTasks.removeValue(forKey: taskID) else { return }
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )
        else {
            task.didFailWithError(URLError(.cannotParseResponse))
            return
        }
        task.didReceive(response)
        if !data.isEmpty {
            task.didReceive(data)
        }
        task.didFinish()
    }

    private static func httpStatus(for error: HermitMediaPolicy.ValidationError) -> Int {
        switch error {
        case .invalidScheme,
             .invalidHost,
             .missingPath,
             .nullByteInPath:
            400
        case .pathOutsideAllowedRoots,
             .deniedSensitivePath,
             .notRegularFile:
            403
        case .notFound:
            404
        }
    }

    nonisolated private static func readSlice(fileURL: URL, offset: Int64, length: Int64) throws -> Data {
        guard length > 0 else { return Data() }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        if offset > 0 {
            try handle.seek(toOffset: UInt64(offset))
        }
        return try handle.read(upToCount: Int(length)) ?? Data()
    }
}

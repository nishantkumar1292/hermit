import Darwin
import Foundation
import os

private let logger = Logger(subsystem: appBundleID, category: "SessionTransport")

/// Bidirectional line-oriented subprocess transport.
/// Local runs use `LocalProcessTransport`; future remote SSH sessions can plug in a remote transport.
protocol ProcessTransport: AnyObject, Sendable {
    var stdoutLines: AsyncStream<String> { get }
    var stderrLines: AsyncStream<String> { get }
    var isRunning: Bool { get }

    func start(
        executablePath: String,
        arguments: [String],
        workingDirectory: String,
        environment: [String: String]
    ) throws
    func writeLine(_ line: String) throws
    func sendInterrupt()
    func terminate()
}

/// File discovery and real-time line tailing transport.
/// Local runs use `LocalFileTailTransport`; future remote sessions can stream over `RemoteHosts`.
protocol FileTailTransport: Sendable {
    func fileExists(at path: String) -> Bool
    func readData(at path: String) throws -> Data
    func modificationDate(at path: String) -> Date?
    func listDirectory(at path: String) -> [String]
    func tailLines(at path: String, pollInterval: Duration) -> AsyncStream<String>
    func tailLineBatches(at path: String, pollInterval: Duration) -> AsyncStream<[String]>
}

extension FileTailTransport {
    func tailLineBatches(at path: String, pollInterval: Duration = .milliseconds(350)) -> AsyncStream<[String]> {
        AsyncStream { continuation in
            let task = Task {
                for await line in tailLines(at: path, pollInterval: pollInterval) {
                    guard !Task.isCancelled else { break }
                    continuation.yield([line])
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}

/// Non-invasive bridge to a live Hermit terminal pane for Companion Mode and PTY fallback.
/// Implemented by `@hermit-ui` on `Pane` without coupling `Agent/Core` to `GhosttyTerminalNSView`.
@MainActor
protocol PTYBridgeTransport: AnyObject {
    /// Sends text into the live PTY (used when submitting from the composer in Companion Mode).
    func sendInput(_ text: String)
    /// Sends Ctrl-C (`ETX`) into the live PTY to interrupt the active run.
    func sendInterrupt()
    /// Captures the visible terminal viewport text, or nil when unavailable.
    func readViewportSnapshot() -> String?
    /// Captures the terminal scrollback text, or nil when unavailable.
    func readScrollbackSnapshot() -> String?
    /// True when the pane's PTY is in non-canonical/raw mode (e.g. a TUI picker).
    func isRawMode() -> Bool
    /// True when the pane's PTY is reading a password (canonical mode with echo off).
    func isReadingPassword() -> Bool
    /// Current working directory of the foreground process, or nil.
    func workingDirectory() -> String?
    /// Full command line of the foreground process, or nil when idle at a shell prompt.
    func foregroundCommand() -> String?
    /// Start timestamp of the foreground process, used to avoid attaching Companion Mode to an older session from another window.
    func foregroundProcessStartDate() -> Date?
}

extension PTYBridgeTransport {
    func foregroundProcessStartDate() -> Date? {
        nil
    }
}

/// Resolves installed CLI binaries across GUI and shell `PATH` locations.
enum CLIPathResolver {
    /// Additional user and Homebrew bin directories that Finder/Dock launches omit from `PATH`.
    static func searchDirectories(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory()
    ) -> [String] {
        var directories: [String] = []
        if let envPath = environment["PATH"] {
            for entry in envPath.split(separator: ":") {
                let path = String(entry)
                if !path.isEmpty, !directories.contains(path) {
                    directories.append(path)
                }
            }
        }
        let defaults = [
            "\(homeDirectory)/.local/bin",
            "\(homeDirectory)/.bun/bin",
            "\(homeDirectory)/.cargo/bin",
            "\(homeDirectory)/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
        ]
        for path in defaults where !directories.contains(path) {
            directories.append(path)
        }
        return directories
    }

    /// Resolves an executable name or absolute path to an executable file on disk.
    static func resolve(
        _ command: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> String? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        if expanded.contains("/") {
            return fileManager.isExecutableFile(atPath: expanded) ? expanded : nil
        }
        for dir in searchDirectories(environment: environment, homeDirectory: homeDirectory) {
            let candidate = (dir as NSString).appendingPathComponent(expanded)
            if fileManager.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    /// Builds a clean child environment with augmented `PATH` and optional overrides.
    static func childEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        overrides: [String: String] = [:],
        homeDirectory: String = NSHomeDirectory()
    ) -> [String: String] {
        var env = base
        env["PATH"] = searchDirectories(environment: base, homeDirectory: homeDirectory).joined(separator: ":")
        for (key, value) in overrides {
            env[key] = value
        }
        return env
    }
}

/// Local `Foundation.Process` implementation of `ProcessTransport`.
final class LocalProcessTransport: ProcessTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutBuffer = Data()
    private var stderrBuffer = Data()

    private let stdoutStreamPair: (stream: AsyncStream<String>, continuation: AsyncStream<String>.Continuation)
    private let stderrStreamPair: (stream: AsyncStream<String>, continuation: AsyncStream<String>.Continuation)

    var stdoutLines: AsyncStream<String> { stdoutStreamPair.stream }
    var stderrLines: AsyncStream<String> { stderrStreamPair.stream }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return process?.isRunning ?? false
    }

    init() {
        stdoutStreamPair = AsyncStream<String>.makeStream()
        stderrStreamPair = AsyncStream<String>.makeStream()
    }

    deinit {
        terminate()
    }

    func start(
        executablePath: String,
        arguments: [String],
        workingDirectory: String,
        environment: [String: String]
    ) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments
        if FileManager.default.fileExists(atPath: workingDirectory) {
            proc.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
        }
        proc.environment = environment

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                self?.flushRemainder(isStderr: false)
                self?.stdoutStreamPair.continuation.finish()
            } else {
                self?.consume(data, isStderr: false)
            }
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                self?.flushRemainder(isStderr: true)
                self?.stderrStreamPair.continuation.finish()
            } else {
                self?.consume(data, isStderr: true)
            }
        }

        proc.terminationHandler = { [weak self] terminated in
            logger.info("harness process exited with status \(terminated.terminationStatus, privacy: .public)")
            self?.lock.lock()
            self?.stdinHandle = nil
            self?.lock.unlock()
        }

        do {
            try proc.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            stdoutStreamPair.continuation.finish()
            stderrStreamPair.continuation.finish()
            throw AgentAdapterError.processStartFailed(EnglishErrorText.describe(error))
        }

        lock.lock()
        process = proc
        stdinHandle = stdinPipe.fileHandleForWriting
        lock.unlock()
    }

    func writeLine(_ line: String) throws {
        lock.lock()
        let handle = stdinHandle
        lock.unlock()
        guard let handle else {
            throw AgentAdapterError.transportClosed
        }
        let payload = line.hasSuffix("\n") ? line : "\(line)\n"
        guard let data = payload.data(using: .utf8) else { return }
        do {
            try handle.write(contentsOf: data)
        } catch {
            throw AgentAdapterError.transportClosed
        }
    }

    func sendInterrupt() {
        lock.lock()
        let pid = process?.isRunning == true ? process?.processIdentifier : nil
        lock.unlock()
        if let pid, pid > 0 {
            kill(pid, SIGINT)
        }
    }

    func terminate() {
        lock.lock()
        let proc = process
        let handle = stdinHandle
        process = nil
        stdinHandle = nil
        lock.unlock()

        try? handle?.close()
        if let proc, proc.isRunning {
            proc.terminate()
        }
        stdoutStreamPair.continuation.finish()
        stderrStreamPair.continuation.finish()
    }

    private func consume(_ chunk: Data, isStderr: Bool) {
        var emitted: [String] = []
        lock.lock()
        if isStderr {
            stderrBuffer.append(chunk)
            emitted = Self.extractLines(from: &stderrBuffer)
        } else {
            stdoutBuffer.append(chunk)
            emitted = Self.extractLines(from: &stdoutBuffer)
        }
        lock.unlock()

        let continuation = isStderr ? stderrStreamPair.continuation : stdoutStreamPair.continuation
        for line in emitted {
            continuation.yield(line)
        }
    }

    private func flushRemainder(isStderr: Bool) {
        lock.lock()
        let data: Data
        if isStderr {
            data = stderrBuffer
            stderrBuffer.removeAll()
        } else {
            data = stdoutBuffer
            stdoutBuffer.removeAll()
        }
        lock.unlock()
        guard !data.isEmpty else { return }
        let line = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        guard !line.isEmpty else { return }
        let continuation = isStderr ? stderrStreamPair.continuation : stdoutStreamPair.continuation
        continuation.yield(line)
    }

    private static func extractLines(from buffer: inout Data) -> [String] {
        var lines: [String] = []
        var scanStart = buffer.startIndex
        while let newlineIndex = buffer[scanStart...].firstIndex(of: 0x0A) {
            let lineData = buffer[scanStart ..< newlineIndex]
            var line = String(decoding: lineData, as: UTF8.self)
            if line.hasSuffix("\r") {
                line.removeLast()
            }
            lines.append(line)
            scanStart = buffer.index(after: newlineIndex)
        }
        if scanStart > buffer.startIndex {
            buffer.removeSubrange(..<scanStart)
        }
        return lines
    }
}

/// Local filesystem implementation of `FileTailTransport` using `DispatchSourceFileSystemObject` plus fallback polling.
final class LocalFileTailTransport: FileTailTransport, Sendable {
    func fileExists(at path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    func readData(at path: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: path))
    }

    func modificationDate(at path: String) -> Date? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return attrs[.modificationDate] as? Date
    }

    func listDirectory(at path: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
    }

    func tailLines(at path: String, pollInterval: Duration = .milliseconds(350)) -> AsyncStream<String> {
        AsyncStream { continuation in
            let task = Task {
                for await batch in tailLineBatches(at: path, pollInterval: pollInterval) {
                    guard !Task.isCancelled else { break }
                    for line in batch {
                        continuation.yield(line)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    func tailLineBatches(at path: String, pollInterval: Duration = .milliseconds(350)) -> AsyncStream<[String]> {
        AsyncStream { continuation in
            let queue = DispatchQueue(label: "com.thdxg.hermit.filetail.\(UUID().uuidString)", qos: .utility)
            let state = TailSessionState(path: path, continuation: continuation)

            let readLatest: @Sendable () -> Void = {
                state.readAppendedLines()
            }

            let sourceHolder = DispatchSourceHolder()
            let installWatcher: @Sendable () -> Void = {
                sourceHolder.replace(path: path, queue: queue) {
                    readLatest()
                }
            }

            queue.async {
                readLatest()
                installWatcher()
            }

            let pollTask = Task.detached(priority: .utility) {
                while !Task.isCancelled {
                    try? await Task.sleep(for: pollInterval)
                    guard !Task.isCancelled else { break }
                    queue.async {
                        if state.needsReopen() {
                            installWatcher()
                        }
                        readLatest()
                    }
                }
            }

            continuation.onTermination = { _ in
                pollTask.cancel()
                queue.async {
                    sourceHolder.cancel()
                }
            }
        }
    }
}

private final class TailSessionState: @unchecked Sendable {
    let path: String
    let continuation: AsyncStream<[String]>.Continuation
    private var offset: UInt64 = 0
    private var partialBuffer = Data()
    private var lastInode: UInt64?

    init(path: String, continuation: AsyncStream<[String]>.Continuation) {
        self.path = path
        self.continuation = continuation
    }

    func needsReopen() -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let inode = attrs[.systemFileNumber] as? UInt64
        else { return false }
        if lastInode == nil {
            lastInode = inode
            return true
        }
        if lastInode != inode {
            lastInode = inode
            offset = 0
            partialBuffer.removeAll()
            return true
        }
        return false
    }

    func readAppendedLines() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let fileSize = attrs[.size] as? UInt64
        else { return }

        if let inode = attrs[.systemFileNumber] as? UInt64 {
            if let previous = lastInode, previous != inode {
                offset = 0
                partialBuffer.removeAll()
            }
            lastInode = inode
        }

        if fileSize < offset {
            offset = 0
            partialBuffer.removeAll()
        }
        guard fileSize > offset else { return }

        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return }
        defer { try? handle.close() }

        do {
            try handle.seek(toOffset: offset)
            let chunk = try handle.readToEnd() ?? Data()
            guard !chunk.isEmpty else { return }
            offset += UInt64(chunk.count)
            partialBuffer.append(chunk)

            // Linear O(N) scan with a single trailing subrange trim instead of O(N^2) prefix removal.
            var batch: [String] = []
            var scanStart = partialBuffer.startIndex
            while let newlineIndex = partialBuffer[scanStart...].firstIndex(of: 0x0A) {
                let lineData = partialBuffer[scanStart ..< newlineIndex]
                var line = String(decoding: lineData, as: UTF8.self)
                if line.hasSuffix("\r") {
                    line.removeLast()
                }
                if !line.isEmpty {
                    batch.append(line)
                }
                scanStart = partialBuffer.index(after: newlineIndex)
            }
            if scanStart > partialBuffer.startIndex {
                partialBuffer.removeSubrange(..<scanStart)
            }
            if !batch.isEmpty {
                continuation.yield(batch)
            }
        } catch {
            logger.debug("tail read failed for \(self.path, privacy: .public): \(EnglishErrorText.describe(error), privacy: .public)")
        }
    }
}

private final class DispatchSourceHolder: @unchecked Sendable {
    private var source: DispatchSourceFileSystemObject?

    func replace(path: String, queue: DispatchQueue, onEvent: @escaping @Sendable () -> Void) {
        cancel()
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }
        let newSource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .delete, .attrib],
            queue: queue
        )
        newSource.setEventHandler(handler: onEvent)
        newSource.setCancelHandler {
            close(fd)
        }
        newSource.resume()
        source = newSource
    }

    func cancel() {
        source?.cancel()
        source = nil
    }
}

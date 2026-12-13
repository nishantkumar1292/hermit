import Foundation
import os

private let logger = Logger(subsystem: appBundleID, category: "JSONRPCStdioClient")

/// Dynamic `Sendable`, `Codable` JSON tree for harness RPC and JSONL codecs without unsafe `Any` captures.
enum JSONValue: Codable, Hashable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
        } else if let intVal = try? container.decode(Int64.self) {
            self = .int(intVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self = .double(doubleVal)
        } else if let stringVal = try? container.decode(String.self) {
            self = .string(stringVal)
        } else if let arrayVal = try? container.decode([JSONValue].self) {
            self = .array(arrayVal)
        } else if let objectVal = try? container.decode([String: JSONValue].self) {
            self = .object(objectVal)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case let .bool(value):
            try container.encode(value)
        case let .int(value):
            try container.encode(value)
        case let .double(value):
            try container.encode(value)
        case let .string(value):
            try container.encode(value)
        case let .array(value):
            try container.encode(value)
        case let .object(value):
            try container.encode(value)
        }
    }

    /// Parses a UTF-8 JSON string into a `JSONValue`.
    static func parse(_ jsonString: String) -> JSONValue? {
        guard let data = jsonString.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// Encodes this value to a single-line compact UTF-8 JSON string.
    func encodeCompactString() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        return String(decoding: data, as: UTF8.self)
    }

    var stringValue: String? {
        if case let .string(value) = self {
            return value
        }
        return nil
    }

    var boolValue: Bool? {
        if case let .bool(value) = self {
            return value
        }
        return nil
    }

    var intValue: Int? {
        switch self {
        case let .int(value):
            Int(value)
        case let .double(value):
            Int(value)
        case let .string(value):
            Int(value)
        default:
            nil
        }
    }

    var int64Value: Int64? {
        switch self {
        case let .int(value):
            value
        case let .double(value):
            Int64(value)
        case let .string(value):
            Int64(value)
        default:
            nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case let .double(value):
            value
        case let .int(value):
            Double(value)
        case let .string(value):
            Double(value)
        default:
            nil
        }
    }

    var arrayValue: [JSONValue]? {
        if case let .array(value) = self {
            return value
        }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case let .object(value) = self {
            return value
        }
        return nil
    }

    subscript(_ key: String) -> JSONValue? {
        if case let .object(dict) = self {
            return dict[key]
        }
        return nil
    }

    subscript(_ index: Int) -> JSONValue? {
        if case let .array(items) = self, items.indices.contains(index) {
            return items[index]
        }
        return nil
    }

    /// Compact string preview for displaying arbitrary tool inputs or outputs.
    var displayPreview: String {
        switch self {
        case .null:
            ""
        case let .string(value):
            value
        case let .bool(value):
            value ? "true" : "false"
        case let .int(value):
            String(value)
        case let .double(value):
            String(value)
        case .array,
             .object:
            (try? encodeCompactString()) ?? ""
        }
    }
}

/// JSON-RPC 2.0 request identifier (integer or string).
enum JSONRPCRequestID: Codable, Hashable {
    case int(Int64)
    case string(String)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intID = try? container.decode(Int64.self) {
            self = .int(intID)
        } else if let strID = try? container.decode(String.self) {
            self = .string(strID)
        } else {
            throw DecodingError.typeMismatch(
                JSONRPCRequestID.self,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Expected int or string id")
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .int(value):
            try container.encode(value)
        case let .string(value):
            try container.encode(value)
        }
    }

    var jsonValue: JSONValue {
        switch self {
        case let .int(value):
            .int(value)
        case let .string(value):
            .string(value)
        }
    }

    var stringKey: String {
        switch self {
        case let .int(value):
            "i:\(value)"
        case let .string(value):
            "s:\(value)"
        }
    }
}

/// Incoming JSON-RPC 2.0 server notification or server-initiated request.
enum JSONRPCIncomingMessage {
    case notification(method: String, params: JSONValue?)
    case request(id: JSONRPCRequestID, method: String, params: JSONValue?)
    case transportEnded
}

/// Newline-delimited JSON-RPC 2.0 stdio client shared by Codex app-server and ACP adapters.
final class JSONRPCStdioClient: @unchecked Sendable {
    private let transport: any ProcessTransport
    private let includeJSONRPCField: Bool
    private let lock = NSLock()
    private var nextID: Int64 = 1
    private var pendingRequests: [String: CheckedContinuation<JSONValue, Error>] = [:]
    private var readerTask: Task<Void, Never>?
    private var stderrTask: Task<Void, Never>?
    private let incomingPair: (stream: AsyncStream<JSONRPCIncomingMessage>, continuation: AsyncStream<JSONRPCIncomingMessage>.Continuation)

    var incomingMessages: AsyncStream<JSONRPCIncomingMessage> { incomingPair.stream }
    var isRunning: Bool { transport.isRunning }

    init(
        transport: any ProcessTransport = LocalProcessTransport(),
        includeJSONRPCField: Bool = true
    ) {
        self.transport = transport
        self.includeJSONRPCField = includeJSONRPCField
        incomingPair = AsyncStream<JSONRPCIncomingMessage>.makeStream()
    }

    deinit {
        stop()
    }

    /// Starts the underlying process transport and begins reading newline-delimited JSON-RPC messages.
    func start(
        executablePath: String,
        arguments: [String],
        workingDirectory: String,
        environment: [String: String]
    ) throws {
        try transport.start(
            executablePath: executablePath,
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: environment
        )
        startReading()
    }

    /// Begins consuming stdout/stderr from an already-started transport (useful in tests).
    func startReading() {
        readerTask?.cancel()
        stderrTask?.cancel()

        readerTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            for await line in transport.stdoutLines {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                handleIncomingLine(trimmed)
            }
            failAllPending(with: AgentAdapterError.transportClosed)
            incomingPair.continuation.yield(.transportEnded)
            incomingPair.continuation.finish()
        }

        stderrTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            for await line in transport.stderrLines {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    logger.debug("rpc stderr: \(trimmed, privacy: .public)")
                }
            }
        }
    }

    /// Sends a JSON-RPC request and suspends until the matching response arrives.
    func sendRequest(method: String, params: JSONValue? = nil) async throws -> JSONValue {
        let requestID = allocateID()
        let key = requestID.stringKey
        var envelope: [String: JSONValue] = [
            "id": requestID.jsonValue,
            "method": .string(method),
        ]
        if includeJSONRPCField {
            envelope["jsonrpc"] = .string("2.0")
        }
        if let params {
            envelope["params"] = params
        }
        let encoded = try JSONValue.object(envelope).encodeCompactString()

        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            pendingRequests[key] = continuation
            lock.unlock()

            do {
                try transport.writeLine(encoded)
            } catch {
                lock.lock()
                let pending = pendingRequests.removeValue(forKey: key)
                lock.unlock()
                pending?.resume(throwing: error)
            }
        }
    }

    /// Sends a JSON-RPC notification (no response expected).
    func sendNotification(method: String, params: JSONValue? = nil) throws {
        var envelope: [String: JSONValue] = [
            "method": .string(method),
        ]
        if includeJSONRPCField {
            envelope["jsonrpc"] = .string("2.0")
        }
        if let params {
            envelope["params"] = params
        }
        let encoded = try JSONValue.object(envelope).encodeCompactString()
        try transport.writeLine(encoded)
    }

    /// Sends a JSON-RPC result response to a server-initiated request.
    func sendResponse(id: JSONRPCRequestID, result: JSONValue) throws {
        var envelope: [String: JSONValue] = [
            "id": id.jsonValue,
            "result": result,
        ]
        if includeJSONRPCField {
            envelope["jsonrpc"] = .string("2.0")
        }
        let encoded = try JSONValue.object(envelope).encodeCompactString()
        try transport.writeLine(encoded)
    }

    /// Sends a JSON-RPC error response to a server-initiated request.
    func sendErrorResponse(id: JSONRPCRequestID, code: Int64, message: String) throws {
        var envelope: [String: JSONValue] = [
            "id": id.jsonValue,
            "error": .object([
                "code": .int(code),
                "message": .string(message),
            ]),
        ]
        if includeJSONRPCField {
            envelope["jsonrpc"] = .string("2.0")
        }
        let encoded = try JSONValue.object(envelope).encodeCompactString()
        try transport.writeLine(encoded)
    }

    /// Sends SIGINT to the underlying child process.
    func sendInterrupt() {
        transport.sendInterrupt()
    }

    /// Terminates the process and cancels all pending RPC continuations.
    func stop() {
        readerTask?.cancel()
        stderrTask?.cancel()
        readerTask = nil
        stderrTask = nil
        transport.terminate()
        failAllPending(with: AgentAdapterError.transportClosed)
        incomingPair.continuation.finish()
    }

    // MARK: - Private helpers

    private func allocateID() -> JSONRPCRequestID {
        lock.lock()
        defer { lock.unlock() }
        let current = nextID
        nextID += 1
        return .int(current)
    }

    private func handleIncomingLine(_ line: String) {
        guard let value = JSONValue.parse(line), let obj = value.objectValue else {
            logger.debug("ignoring non-JSON line from rpc process: \(line.prefix(120), privacy: .public)")
            return
        }

        let method = obj["method"]?.stringValue
        let requestID = parseRequestID(obj["id"])

        // 1. Response to a client-initiated request (no method, has id).
        if method == nil, let requestID {
            let key = requestID.stringKey
            lock.lock()
            let continuation = pendingRequests.removeValue(forKey: key)
            lock.unlock()
            guard let continuation else { return }

            if let errorObj = obj["error"] {
                let message = errorObj["message"]?.stringValue ?? errorObj.displayPreview
                continuation.resume(throwing: AgentAdapterError.invalidResponse(message))
            } else {
                continuation.resume(returning: obj["result"] ?? .null)
            }
            return
        }

        // 2. Server-initiated request (has method AND id).
        if let method, let requestID {
            incomingPair.continuation.yield(.request(id: requestID, method: method, params: obj["params"]))
            return
        }

        // 3. Server notification (has method, no id).
        if let method {
            incomingPair.continuation.yield(.notification(method: method, params: obj["params"]))
        }
    }

    private func parseRequestID(_ value: JSONValue?) -> JSONRPCRequestID? {
        guard let value else { return nil }
        switch value {
        case let .int(number):
            return .int(number)
        case let .double(number):
            return .int(Int64(number))
        case let .string(text):
            return .string(text)
        default:
            return nil
        }
    }

    private func failAllPending(with error: Error) {
        lock.lock()
        let pending = pendingRequests
        pendingRequests.removeAll()
        lock.unlock()
        for (_, continuation) in pending {
            continuation.resume(throwing: error)
        }
    }
}

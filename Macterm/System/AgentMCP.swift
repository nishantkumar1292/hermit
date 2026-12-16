import CoreFoundation
import Foundation
import TOMLDecoder

enum AgentMCP {
    fileprivate enum Transport: Equatable {
        case stdio(command: String, args: [String], env: [String: String])
        case http(url: String, headers: [String: String])
    }

    struct Server: Equatable {
        fileprivate let transport: Transport

        /// Never run a new local command or copy private fields without an explicit selection.
        var needsReview: Bool {
            switch transport {
            case .stdio: return true
            case let .http(url, headers):
                guard headers.isEmpty, let endpoint = URLComponents(string: url),
                      endpoint.scheme?.lowercased() == "https", let host = endpoint.host?.lowercased(),
                      endpoint.user == nil, endpoint.password == nil, endpoint.query == nil, endpoint.fragment == nil,
                      endpoint.port == nil || endpoint.port == 443, ["", "/", "/mcp", "/mcp/"].contains(endpoint.percentEncodedPath)
                else { return true }
                return !host.contains(".") || host.contains(":") || host.last?.isNumber == true ||
                    [".local", ".localhost", ".internal", ".lan", ".home", ".test"].contains(where: host.hasSuffix)
            }
        }
    }

    enum Entry: Equatable {
        case portable(Server)
        case disabled
        case unsupported
    }

    private enum Failure: Error { case invalidDocument }

    /// Decode only the user server table. Keep every occupied name, including one with an unknown format.
    static func entries(in data: Data, for kind: ResumableAgentKind) throws -> [String: Entry] {
        guard !data.isEmpty else { return [:] }
        do {
            let document: [String: Any]
            let key: String
            if kind == .codex {
                document = try Dictionary(TOMLTable(source: data))
                key = "mcp_servers"
            } else {
                guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.invalidDocument }
                document = root
                key = "mcpServers"
            }
            guard let value = document[key] else { return [:] }
            guard let records = value as? [String: Any] else { throw Failure.invalidDocument }
            return Dictionary(uniqueKeysWithValues: records.map { name, raw in
                guard validName(name), let fields = raw as? [String: Any] else { return (name, Entry.unsupported) }
                return (name, Record(fields: fields.mapValues(Field.init)).entry(for: kind))
            })
        } catch {
            // A parser error can contain the source text.
            throw Failure.invalidDocument
        }
    }

    static func adding(_ servers: [String: Server], to data: Data, for kind: ResumableAgentKind) throws -> Data {
        let current = try entries(in: data, for: kind)
        let missing = servers.filter { current[$0.key] == nil }
        guard !missing.isEmpty else { return data }
        guard missing.keys.allSatisfy(validName) else { throw Failure.invalidDocument }

        let output: Data
        do {
            if kind == .codex {
                var text = ""
                for name in missing.keys.sorted() {
                    guard let server = missing[name] else { continue }
                    text += "\n[mcp_servers.\(name)]\n"
                    for (key, field) in server.fields(for: kind).sorted(by: { $0.key < $1.key }) {
                        try text += "\(key) = \(field.toml())\n"
                    }
                }
                output = data + Data(text.utf8)
            } else {
                let fields = missing.mapValues { $0.fields(for: kind).mapValues(\.json) }
                output = try insertingJSON(fields, into: data)
            }
            let expected = current.merging(missing.mapValues(Entry.portable)) { first, _ in first }
            guard try entries(in: output, for: kind) == expected else { throw Failure.invalidDocument }
        } catch {
            throw Failure.invalidDocument
        }
        return output
    }

    private static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.allSatisfy { byte in
            (65 ... 90).contains(byte) || (97 ... 122).contains(byte) || (48 ... 57).contains(byte) || byte == 45 || byte == 95
        }
    }

    fileprivate enum Field: Equatable {
        case string(String)
        case strings([String])
        case map([String: String])
        case bool(Bool)
        case unknown

        init(_ value: Any) {
            switch value {
            case let string as String: self = .string(string)
            case let strings as [String]: self = .strings(strings)
            case let map as [String: String]: self = .map(map)
            case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): self = .bool(number.boolValue)
            default: self = .unknown
            }
        }

        var json: Any {
            switch self {
            case let .string(value): value
            case let .strings(value): value
            case let .map(value): value
            case let .bool(value): value
            case .unknown: NSNull()
            }
        }

        func toml() throws -> String {
            if case let .map(map) = self {
                let members = try map.sorted { $0.key < $1.key }.map { key, value in
                    try "\(Field.string(key).toml()) = \(Field.string(value).toml())"
                }
                return "{ " + members.joined(separator: ", ") + " }"
            }
            let encoded = try JSONSerialization.data(withJSONObject: json, options: [.fragmentsAllowed, .withoutEscapingSlashes])
            return String(decoding: encoded, as: UTF8.self)
        }
    }

    private struct Record {
        let fields: [String: Field]

        func entry(for kind: ResumableAgentKind) -> Entry {
            var values = fields
            if kind != .claude {
                let key = kind == .codex ? "enabled" : "disabled"
                if let flag = values.removeValue(forKey: key) {
                    guard case let .bool(value) = flag else { return .unsupported }
                    if value == (kind == .antigravity) {
                        return .disabled
                    }
                }
            }
            let type = kind == .claude ? values.removeValue(forKey: "type") : nil
            if let executable = values.removeValue(forKey: "command") {
                guard case let .string(command) = executable, type == nil || type == .string("stdio"),
                      case let .strings(args) = values.removeValue(forKey: "args") ?? .strings([]),
                      case let .map(env) = values.removeValue(forKey: "env") ?? .map([:]),
                      !command.isEmpty, command.first != "~", !command.contains("/") || command.hasPrefix("/")
                else { return .unsupported }
                if kind == .codex, values["env_vars"] == .strings([]) {
                    values.removeValue(forKey: "env_vars")
                }
                guard values.isEmpty, ([command] + args + env.keys + env.values).allSatisfy(Self.literal) else { return .unsupported }
                return .portable(Server(transport: .stdio(command: command, args: args, env: env)))
            }

            let urlKey = kind == .antigravity && values["serverUrl"] != nil ? "serverUrl" : "url"
            let headerKey = kind == .codex ? "http_headers" : "headers"
            guard kind != .claude || type == .string("http") || type == .string("streamable-http"),
                  case let .string(url) = values.removeValue(forKey: urlKey),
                  case let .map(headers) = values.removeValue(forKey: headerKey) ?? .map([:]),
                  values.isEmpty, ([url] + headers.keys + headers.values).allSatisfy(Self.literal),
                  let endpoint = URLComponents(string: url), let host = endpoint.host, !host.isEmpty,
                  let scheme = endpoint.scheme?.lowercased(), ["http", "https"].contains(scheme)
            else { return .unsupported }
            return .portable(Server(transport: .http(url: url, headers: headers)))
        }

        private static func literal(_ value: String) -> Bool {
            !value.contains("$") && !value.contains("{{") && !value.contains("{env:") &&
                value.rangeOfCharacter(from: .controlCharacters) == nil
        }
    }

    /// Insert new members in the source bytes. This keeps the original numbers, key order, and whitespace.
    private static func insertingJSON(_ servers: [String: [String: Any]], into data: Data) throws -> Data {
        let bytes = Array(data.isEmpty ? Data("{}".utf8) : data)
        func nextToken(_ start: Int) -> Int {
            var index = start
            while index < bytes.count, [9, 10, 13, 32].contains(bytes[index]) {
                index += 1
            }
            return index
        }

        let root = nextToken(0)
        guard root < bytes.count, bytes[root] == 123 else { throw Failure.invalidDocument }
        var object: Int?
        var depth = 0
        var index = root
        while index < bytes.count {
            switch bytes[index] {
            case 123,
                 91: depth += 1
            case 125,
                 93: depth -= 1
            case 34:
                let start = index
                index += 1
                while index < bytes.count, bytes[index] != 34 {
                    index += bytes[index] == 92 ? 2 : 1
                }
                guard index < bytes.count else { throw Failure.invalidDocument }
                let colon = nextToken(index + 1)
                if depth == 1, colon < bytes.count, bytes[colon] == 58,
                   try JSONDecoder().decode(String.self, from: Data(bytes[start ... index])) == "mcpServers"
                {
                    let opening = nextToken(colon + 1)
                    guard object == nil, opening < bytes.count, bytes[opening] == 123 else { throw Failure.invalidDocument }
                    object = opening
                }
            default: break
            }
            index += 1
        }
        let fields: [String: Any] = object == nil ? ["mcpServers": servers] : servers
        let encoded = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
        let offset = (object ?? root) + 1
        var result = Data(bytes[..<offset])
        result.append(contentsOf: encoded.dropFirst().dropLast())
        let following = nextToken(offset)
        guard following < bytes.count else { throw Failure.invalidDocument }
        if bytes[following] != 125 {
            result.append(44)
        }
        result.append(contentsOf: bytes[offset...])
        return result
    }
}

private extension AgentMCP.Server {
    func fields(for kind: ResumableAgentKind) -> [String: AgentMCP.Field] {
        var result: [String: AgentMCP.Field] = [:]
        switch transport {
        case let .stdio(command, args, env):
            result["command"] = .string(command)
            if !args.isEmpty {
                result["args"] = .strings(args)
            }
            if !env.isEmpty {
                result["env"] = .map(env)
            }
            if kind == .claude {
                result["type"] = .string("stdio")
            }
        case let .http(url, headers):
            result[kind == .antigravity ? "serverUrl" : "url"] = .string(url)
            if !headers.isEmpty {
                result[kind == .codex ? "http_headers" : "headers"] = .map(headers)
            }
            if kind == .claude {
                result["type"] = .string("http")
            }
        }
        return result
    }
}

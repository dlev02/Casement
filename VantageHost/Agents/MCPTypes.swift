import Foundation

/// Any JSON value: what MCP requests carry and what the endpoint answers with.
nonisolated enum JSONValue: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value):
            // Whole numbers go out without a fraction (ids, sizes), as clients sent them.
            if value.rounded() == value, abs(value) < 9_007_199_254_740_992 { try container.encode(Int64(value)) }
            else { try container.encode(value) }
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    subscript(key: String) -> JSONValue? {
        if case .object(let object) = self { return object[key] }
        return nil
    }

    var stringValue: String? { if case .string(let value) = self { value } else { nil } }
    var doubleValue: Double? { if case .number(let value) = self { value } else { nil } }
    var intValue: Int? {
        guard case .number(let value) = self, value.rounded() == value, abs(value) < 1e15 else { return nil }
        return Int(value)
    }
    var boolValue: Bool? { if case .bool(let value) = self { value } else { nil } }
    var arrayValue: [JSONValue]? { if case .array(let value) = self { value } else { nil } }
    var objectValue: [String: JSONValue]? { if case .object(let value) = self { value } else { nil } }

    static func parse(_ data: Data) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: data)
    }

    func encoded() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)) ?? Data("null".utf8)
    }

    /// Compact text for the log and tool results.
    var compactText: String { String(decoding: encoded(), as: UTF8.self) }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
                     ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByFloatLiteral {
    nonisolated init(stringLiteral value: String) { self = .string(value) }
    nonisolated init(booleanLiteral value: Bool) { self = .bool(value) }
    nonisolated init(integerLiteral value: Int) { self = .number(Double(value)) }
    nonisolated init(floatLiteral value: Double) { self = .number(value) }
    nonisolated init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    nonisolated init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

/// JSON-RPC 2.0 error codes the endpoint answers with.
nonisolated enum JSONRPCError {
    static let parseError = -32700
    static let invalidRequest = -32600
    static let methodNotFound = -32601
    static let invalidParams = -32602
    /// 2026-07-28: an `Mcp-*` header says something other than the body.
    static let headerMismatch = -32020
    /// 2026-07-28: a protocol version this server doesn't speak.
    static let unsupportedVersion = -32022
    /// The request has no usable token.
    static let unauthorized = -32001
    /// The token is good but the program presenting it isn't the one it belongs to.
    static let forbidden = -32003
}

/// One tool call's answer, as MCP's `CallToolResult`.
nonisolated struct ToolResult: Sendable, Equatable {
    enum Content: Sendable, Equatable {
        case text(String)
        case image(Data, mimeType: String)
    }

    var content: [Content]
    var isError: Bool

    static func text(_ text: String) -> ToolResult { ToolResult(content: [.text(text)], isError: false) }
    static func error(_ text: String) -> ToolResult { ToolResult(content: [.text(text)], isError: true) }
    /// A JSON object as the result's only text block.
    static func json(_ value: JSONValue) -> ToolResult { ToolResult(content: [.text(value.compactText)], isError: false) }

    var json: JSONValue {
        .object([
            "content": .array(content.map { item in
                switch item {
                case .text(let text): ["type": "text", "text": .string(text)]
                case .image(let data, let mimeType): ["type": "image", "mimeType": .string(mimeType), "data": .string(data.base64EncodedString())]
                }
            }),
            "isError": .bool(isError),
        ])
    }

    /// The text blocks joined, for the log.
    var text: String {
        content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n")
    }
}

/// Who an MCP client says it is (`clientInfo`), for the log and Settings.
nonisolated struct MCPClientInfo: Sendable, Equatable, Codable {
    var name: String
    var version: String?

    init(name: String, version: String? = nil) {
        self.name = name
        self.version = version
    }

    init?(_ json: JSONValue?) {
        guard let name = json?["name"]?.stringValue else { return nil }
        self.name = String(name.prefix(80))
        self.version = json?["version"]?.stringValue.map { String($0.prefix(40)) }
    }

    var description: String { version.map { "\(name) \($0)" } ?? name }
}

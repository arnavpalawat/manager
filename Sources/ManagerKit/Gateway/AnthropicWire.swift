import CryptoKit
import Foundation

// The Anthropic Messages API request as Claude Code sends it, decoded into values the OpenAI and
// Gemini translators can walk without touching raw JSON. Decoding is tolerant: unknown fields are
// kept in `raw`, unknown content blocks become `.other`, and only a body that cannot be a Messages
// request at all is rejected.

// MARK: JSON values

/// A JSON document that keeps what `JSONSerialization` loses: integers stay exact (`.int` versus
/// `.double`, so a token count never turns into `1e+05`) and object members keep their order, so
/// a tool's input schema reaches the upstream model in the order its author wrote it.
public enum JSONValue: Hashable, Sendable {
    case null
    case bool(Bool)
    /// A number written without a fraction or exponent that fits in 64 bits.
    case int(Int64)
    /// Every other number.
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object(JSONObject)

    /// Nesting deeper than this is rejected by the parser. Real requests stay far below it, and
    /// the cap keeps a hostile body from exhausting the stack of the task that parses it.
    public static let maxDepth = 128

    public struct ParseError: Error, Equatable, Sendable, CustomStringConvertible {
        /// Byte offset where parsing stopped.
        public let offset: Int
        public let reason: String

        public var description: String { "invalid JSON at byte \(offset): \(reason)" }
    }

    /// Parses one complete JSON document; trailing non-whitespace is an error.
    public init(data: Data) throws {
        var reader = JSONReader(bytes: [UInt8](data))
        self = try reader.document()
    }

    public init(parsing text: String) throws {
        try self.init(data: Data(text.utf8))
    }
}

/// A JSON object whose members keep their insertion order. Equality and hashing ignore order,
/// as JSON itself does; serialization uses it. Assigning nil removes a member.
public struct JSONObject: Hashable, Sendable, Sequence, ExpressibleByDictionaryLiteral {
    public private(set) var keys: [String] = []
    private var storage: [String: JSONValue] = [:]

    public init() {}

    /// A repeated key keeps its first position and its last value, as most JSON readers do.
    public init(_ pairs: [(String, JSONValue)]) {
        for (key, value) in pairs { self[key] = value }
    }

    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self.init(elements)
    }

    public subscript(key: String) -> JSONValue? {
        get { storage[key] }
        set {
            if let newValue {
                if storage.updateValue(newValue, forKey: key) == nil { keys.append(key) }
            } else if storage.removeValue(forKey: key) != nil {
                keys.removeAll { $0 == key }
            }
        }
    }

    public var count: Int { keys.count }
    public var isEmpty: Bool { keys.isEmpty }
    public var dictionary: [String: JSONValue] { storage }

    public func makeIterator() -> Array<(key: String, value: JSONValue)>.Iterator {
        keys.compactMap { key in storage[key].map { (key: key, value: $0) } }.makeIterator()
    }

    public static func == (lhs: JSONObject, rhs: JSONObject) -> Bool { lhs.storage == rhs.storage }

    public func hash(into hasher: inout Hasher) { hasher.combine(storage) }
}

// MARK: JSON accessors

extension JSONValue {
    /// The member `key` of an object; nil for a missing key or a value that is not an object.
    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    /// The element at `index` of an array; nil when out of range or not an array.
    public subscript(index: Int) -> JSONValue? {
        if case .array(let a) = self, a.indices.contains(index) { return a[index] }
        return nil
    }

    public var isNull: Bool { self == .null }

    public var asString: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var asBool: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var asInt64: Int64? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int64(exactly: d)
        default: return nil
        }
    }

    /// Integers, and doubles with no fractional part that fit (some clients write `1024.0`).
    public var asInt: Int? { asInt64.flatMap { Int(exactly: $0) } }

    public var asDouble: Double? {
        switch self {
        case .int(let i): return Double(i)
        case .double(let d): return d
        default: return nil
        }
    }

    public var asArray: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var asObject: JSONObject? {
        if case .object(let o) = self { return o }
        return nil
    }
}

// MARK: JSON literals

extension JSONValue: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral,
    ExpressibleByDictionaryLiteral {
    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int64) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) { self = .object(JSONObject(elements)) }
}

// MARK: JSON serialization

extension JSONValue {
    /// Compact JSON. Members are written in insertion order unless `sortedKeys` asks for a
    /// stable alphabetical order (for hashing or comparing). Non-finite doubles, which JSON
    /// cannot express, are written as `null`.
    public func serialized(sortedKeys: Bool = false) -> Data {
        var out: [UInt8] = []
        out.reserveCapacity(256)
        JSONValue.write(self, into: &out, sortedKeys: sortedKeys)
        return Data(out)
    }

    public func serializedString(sortedKeys: Bool = false) -> String {
        String(decoding: serialized(sortedKeys: sortedKeys), as: UTF8.self)
    }

    private static func write(_ value: JSONValue, into out: inout [UInt8], sortedKeys: Bool) {
        switch value {
        case .null: out.append(contentsOf: Array("null".utf8))
        case .bool(let b): out.append(contentsOf: Array((b ? "true" : "false").utf8))
        case .int(let i): out.append(contentsOf: Array(String(i).utf8))
        case .double(let d): out.append(contentsOf: Array((d.isFinite ? "\(d)" : "null").utf8))
        case .string(let s): writeString(s, into: &out)
        case .array(let items):
            out.append(UInt8(ascii: "["))
            for (n, item) in items.enumerated() {
                if n > 0 { out.append(UInt8(ascii: ",")) }
                write(item, into: &out, sortedKeys: sortedKeys)
            }
            out.append(UInt8(ascii: "]"))
        case .object(let object):
            out.append(UInt8(ascii: "{"))
            let keys = sortedKeys ? object.keys.sorted() : object.keys
            for (n, key) in keys.enumerated() {
                guard let member = object[key] else { continue }
                if n > 0 { out.append(UInt8(ascii: ",")) }
                writeString(key, into: &out)
                out.append(UInt8(ascii: ":"))
                write(member, into: &out, sortedKeys: sortedKeys)
            }
            out.append(UInt8(ascii: "}"))
        }
    }

    private static func writeString(_ s: String, into out: inout [UInt8]) {
        let hex = Array("0123456789abcdef".utf8)
        out.append(UInt8(ascii: "\""))
        for byte in s.utf8 {
            switch byte {
            case UInt8(ascii: "\""): out.append(contentsOf: [0x5C, 0x22])
            case UInt8(ascii: "\\"): out.append(contentsOf: [0x5C, 0x5C])
            case 0x0A: out.append(contentsOf: [0x5C, UInt8(ascii: "n")])
            case 0x0D: out.append(contentsOf: [0x5C, UInt8(ascii: "r")])
            case 0x09: out.append(contentsOf: [0x5C, UInt8(ascii: "t")])
            case 0x08: out.append(contentsOf: [0x5C, UInt8(ascii: "b")])
            case 0x0C: out.append(contentsOf: [0x5C, UInt8(ascii: "f")])
            case 0..<0x20:
                out.append(contentsOf: Array("\\u00".utf8))
                out.append(hex[Int(byte >> 4)])
                out.append(hex[Int(byte & 0x0F)])
            default: out.append(byte)
            }
        }
        out.append(UInt8(ascii: "\""))
    }
}

// MARK: JSON Codable

extension JSONValue: Codable {
    private struct MemberKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    /// Through `Decoder` member order is not observable, so objects decoded this way have their
    /// keys sorted. Prefer `init(data:)`, which keeps the order and exact integers.
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? c.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? c.decode(Double.self) {
            self = .double(d)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else if let o = try? c.decode([String: JSONValue].self) {
            self = .object(JSONObject(o.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }))
        } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "not a JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .null:
            var c = encoder.singleValueContainer()
            try c.encodeNil()
        case .bool(let b):
            var c = encoder.singleValueContainer()
            try c.encode(b)
        case .int(let i):
            var c = encoder.singleValueContainer()
            try c.encode(i)
        case .double(let d):
            var c = encoder.singleValueContainer()
            try c.encode(d)
        case .string(let s):
            var c = encoder.singleValueContainer()
            try c.encode(s)
        case .array(let items):
            var c = encoder.unkeyedContainer()
            for item in items { try c.encode(item) }
        case .object(let object):
            var c = encoder.container(keyedBy: MemberKey.self)
            for (key, value) in object { try c.encode(value, forKey: MemberKey(stringValue: key)) }
        }
    }
}

// MARK: JSON reader

/// A strict RFC 8259 reader over bytes. Written by hand because Foundation's readers drop
/// member order and cannot tell `1` from `1.0`.
private struct JSONReader {
    let bytes: [UInt8]
    var i = 0

    init(bytes: [UInt8]) { self.bytes = bytes }

    mutating func document() throws -> JSONValue {
        skipWhitespace()
        let value = try parseValue(depth: 0)
        skipWhitespace()
        guard i == bytes.count else { throw fail("unexpected data after the document") }
        return value
    }

    private func fail(_ reason: String) -> JSONValue.ParseError {
        JSONValue.ParseError(offset: i, reason: reason)
    }

    private mutating func skipWhitespace() {
        while i < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[i]) { i += 1 }
    }

    private mutating func parseValue(depth: Int) throws -> JSONValue {
        guard depth <= JSONValue.maxDepth else { throw fail("nesting too deep") }
        guard i < bytes.count else { throw fail("unexpected end of input") }
        switch bytes[i] {
        case UInt8(ascii: "{"): return try parseObject(depth: depth)
        case UInt8(ascii: "["): return try parseArray(depth: depth)
        case UInt8(ascii: "\""): return .string(try parseString())
        case UInt8(ascii: "t"): try literal("true"); return .bool(true)
        case UInt8(ascii: "f"): try literal("false"); return .bool(false)
        case UInt8(ascii: "n"): try literal("null"); return .null
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return try parseNumber()
        default: throw fail("unexpected character")
        }
    }

    private mutating func literal(_ word: String) throws {
        let w = Array(word.utf8)
        guard i + w.count <= bytes.count, Array(bytes[i..<i + w.count]) == w else { throw fail("invalid literal") }
        i += w.count
    }

    private mutating func parseObject(depth: Int) throws -> JSONValue {
        i += 1
        var object = JSONObject()
        skipWhitespace()
        if i < bytes.count, bytes[i] == UInt8(ascii: "}") { i += 1; return .object(object) }
        while true {
            skipWhitespace()
            guard i < bytes.count, bytes[i] == UInt8(ascii: "\"") else { throw fail("expected a member name") }
            let key = try parseString()
            skipWhitespace()
            guard i < bytes.count, bytes[i] == UInt8(ascii: ":") else { throw fail("expected ':'") }
            i += 1
            skipWhitespace()
            object[key] = try parseValue(depth: depth + 1)
            skipWhitespace()
            guard i < bytes.count else { throw fail("unterminated object") }
            if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
            if bytes[i] == UInt8(ascii: "}") { i += 1; return .object(object) }
            throw fail("expected ',' or '}'")
        }
    }

    private mutating func parseArray(depth: Int) throws -> JSONValue {
        i += 1
        var items: [JSONValue] = []
        skipWhitespace()
        if i < bytes.count, bytes[i] == UInt8(ascii: "]") { i += 1; return .array(items) }
        while true {
            skipWhitespace()
            items.append(try parseValue(depth: depth + 1))
            skipWhitespace()
            guard i < bytes.count else { throw fail("unterminated array") }
            if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
            if bytes[i] == UInt8(ascii: "]") { i += 1; return .array(items) }
            throw fail("expected ',' or ']'")
        }
    }

    /// Invalid UTF-8 and unpaired surrogate escapes become U+FFFD rather than failing: text is
    /// relayed, not interpreted, so a stray byte should not cost the user their request.
    private mutating func parseString() throws -> String {
        i += 1
        var out: [UInt8] = []
        var runStart = i
        while i < bytes.count {
            let byte = bytes[i]
            if byte == UInt8(ascii: "\"") {
                out.append(contentsOf: bytes[runStart..<i])
                i += 1
                return String(decoding: out, as: UTF8.self)
            }
            if byte < 0x20 { throw fail("control character in string") }
            if byte != UInt8(ascii: "\\") { i += 1; continue }
            out.append(contentsOf: bytes[runStart..<i])
            i += 1
            guard i < bytes.count else { break }
            let escape = bytes[i]
            i += 1
            switch escape {
            case UInt8(ascii: "\""): out.append(0x22)
            case UInt8(ascii: "\\"): out.append(0x5C)
            case UInt8(ascii: "/"): out.append(0x2F)
            case UInt8(ascii: "b"): out.append(0x08)
            case UInt8(ascii: "f"): out.append(0x0C)
            case UInt8(ascii: "n"): out.append(0x0A)
            case UInt8(ascii: "r"): out.append(0x0D)
            case UInt8(ascii: "t"): out.append(0x09)
            case UInt8(ascii: "u"): out.append(contentsOf: Array(String(try unicodeEscape()).utf8))
            default: throw fail("invalid escape")
            }
            runStart = i
        }
        throw fail("unterminated string")
    }

    /// Reads the hex digits after `\u`, joining a surrogate pair when one follows.
    private mutating func unicodeEscape() throws -> Character {
        let high = try hex4()
        if (0xD800...0xDBFF).contains(high), i + 1 < bytes.count,
           bytes[i] == UInt8(ascii: "\\"), bytes[i + 1] == UInt8(ascii: "u") {
            let save = i
            i += 2
            let low = try hex4()
            if (0xDC00...0xDFFF).contains(low),
               let scalar = Unicode.Scalar(0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00)) {
                return Character(scalar)
            }
            i = save
        }
        return Character(Unicode.Scalar(high) ?? "\u{FFFD}")
    }

    private mutating func hex4() throws -> UInt32 {
        guard i + 4 <= bytes.count else { throw fail("truncated \\u escape") }
        var value: UInt32 = 0
        for byte in bytes[i..<i + 4] {
            guard let digit = Character(Unicode.Scalar(byte)).hexDigitValue else { throw fail("invalid \\u escape") }
            value = value << 4 | UInt32(digit)
        }
        i += 4
        return value
    }

    private mutating func parseNumber() throws -> JSONValue {
        let start = i
        var integral = true
        if bytes[i] == UInt8(ascii: "-") { i += 1 }
        guard i < bytes.count, isDigit(bytes[i]) else { throw fail("invalid number") }
        if bytes[i] == UInt8(ascii: "0") {
            i += 1
        } else {
            while i < bytes.count, isDigit(bytes[i]) { i += 1 }
        }
        if i < bytes.count, bytes[i] == UInt8(ascii: ".") {
            integral = false
            i += 1
            guard i < bytes.count, isDigit(bytes[i]) else { throw fail("invalid number") }
            while i < bytes.count, isDigit(bytes[i]) { i += 1 }
        }
        if i < bytes.count, bytes[i] == UInt8(ascii: "e") || bytes[i] == UInt8(ascii: "E") {
            integral = false
            i += 1
            if i < bytes.count, bytes[i] == UInt8(ascii: "+") || bytes[i] == UInt8(ascii: "-") { i += 1 }
            guard i < bytes.count, isDigit(bytes[i]) else { throw fail("invalid number") }
            while i < bytes.count, isDigit(bytes[i]) { i += 1 }
        }
        let text = String(decoding: bytes[start..<i], as: UTF8.self)
        if integral, let value = Int64(text) { return .int(value) }
        guard let value = Double(text), value.isFinite else { throw fail("number out of range") }
        return .double(value)
    }

    private func isDigit(_ byte: UInt8) -> Bool { byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") }
}

// MARK: Request model

/// One `POST /v1/messages` body from Claude Code, normalised: string shorthands become blocks,
/// optional arrays become empty arrays, and everything the translators do not need stays in
/// `raw`. Translators read this; the Claude adapter relays the original bytes instead.
public struct AnthropicRequest: Equatable, Sendable {
    public var model: String
    /// The system prompt as blocks; a plain string arrives as one block.
    public var system: [SystemBlock]
    public var messages: [Message]
    public var tools: [Tool]
    public var toolChoice: ToolChoice?
    public var maxTokens: Int?
    public var temperature: Double?
    public var topP: Double?
    public var topK: Int?
    public var stopSequences: [String]
    public var thinking: Thinking?
    /// `output_config` as sent (Claude Code puts the reasoning effort here).
    public var outputConfig: JSONValue?
    /// `metadata.user_id`. Claude Code sends a JSON string holding its session id.
    public var metadataUserID: String?
    public var stream: Bool
    /// The whole body, for fields this model does not name.
    public var raw: JSONObject

    public init(model: String, system: [SystemBlock] = [], messages: [Message] = [], tools: [Tool] = [],
                toolChoice: ToolChoice? = nil, maxTokens: Int? = nil, temperature: Double? = nil,
                topP: Double? = nil, topK: Int? = nil, stopSequences: [String] = [], thinking: Thinking? = nil,
                outputConfig: JSONValue? = nil, metadataUserID: String? = nil, stream: Bool = false,
                raw: JSONObject = JSONObject()) {
        self.model = model
        self.system = system
        self.messages = messages
        self.tools = tools
        self.toolChoice = toolChoice
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.topP = topP
        self.topK = topK
        self.stopSequences = stopSequences
        self.thinking = thinking
        self.outputConfig = outputConfig
        self.metadataUserID = metadataUserID
        self.stream = stream
        self.raw = raw
    }

    public struct SystemBlock: Equatable, Sendable {
        public var text: String
        /// Anthropic prompt-cache marker; other vendors cache on their own and ignore it.
        public var cacheControl: JSONValue?

        public init(text: String, cacheControl: JSONValue? = nil) {
            self.text = text
            self.cacheControl = cacheControl
        }
    }

    public enum Role: String, Equatable, Sendable {
        case user, assistant
    }

    public struct Message: Equatable, Sendable {
        public var role: Role
        public var content: [ContentBlock]

        public init(role: Role, content: [ContentBlock]) {
            self.role = role
            self.content = content
        }
    }

    public enum ContentBlock: Equatable, Sendable {
        case text(String)
        /// An inline image; `base64` is the encoded bytes without a `data:` prefix.
        case image(mediaType: String, base64: String)
        case imageURL(String)
        /// PDFs and other documents, kept as sent because each vendor accepts different shapes.
        case document(JSONValue)
        case toolUse(id: String, name: String, input: JSONValue)
        /// Only carries the id; `AnthropicRequest.toolNameByUseID` recovers the tool's name.
        case toolResult(toolUseID: String, content: [ContentBlock], isError: Bool)
        case thinking(text: String, signature: String?)
        case redactedThinking(data: String)
        /// Any block type this model does not know (server tool results, citations, newer
        /// types). Kept whole so an unknown block never fails the request.
        case other(type: String, raw: JSONValue)

        /// The block in Anthropic's wire shape. Lossy only for fields the model drops, such as
        /// `cache_control` on a text block.
        public var json: JSONValue {
            switch self {
            case .text(let text):
                return ["type": "text", "text": .string(text)]
            case .image(let mediaType, let data):
                return ["type": "image",
                        "source": ["type": "base64", "media_type": .string(mediaType), "data": .string(data)]]
            case .imageURL(let url):
                return ["type": "image", "source": ["type": "url", "url": .string(url)]]
            case .document(let raw), .other(_, let raw):
                return raw
            case .toolUse(let id, let name, let input):
                return ["type": "tool_use", "id": .string(id), "name": .string(name), "input": input]
            case .toolResult(let id, let content, let isError):
                var o: JSONObject = ["type": "tool_result", "tool_use_id": .string(id),
                                     "content": .array(content.map(\.json))]
                if isError { o["is_error"] = true }
                return .object(o)
            case .thinking(let text, let signature):
                var o: JSONObject = ["type": "thinking", "thinking": .string(text)]
                if let signature { o["signature"] = .string(signature) }
                return .object(o)
            case .redactedThinking(let data):
                return ["type": "redacted_thinking", "data": .string(data)]
            }
        }
    }

    public struct Tool: Equatable, Sendable {
        public var name: String
        public var description: String?
        /// JSON Schema for the input; `{"type":"object","properties":{}}` when none was sent.
        public var inputSchema: JSONValue
        /// Set for Anthropic-defined tools such as `web_search_20250305`; nil or `custom` for
        /// Claude Code's own tools.
        public var type: String?
        /// The definition as sent, for server-tool settings such as `max_uses`.
        public var raw: JSONObject

        public init(name: String, description: String? = nil,
                    inputSchema: JSONValue = ["type": "object", "properties": [:]],
                    type: String? = nil, raw: JSONObject = JSONObject()) {
            self.name = name
            self.description = description
            self.inputSchema = inputSchema
            self.type = type
            self.raw = raw
        }

        /// Tools Anthropic runs on its side. No other vendor can execute them, so translators
        /// leave them out.
        public var isServerTool: Bool {
            guard let type else { return false }
            return type != "custom"
        }
    }

    public struct ToolChoice: Equatable, Sendable {
        /// `noTools` is Anthropic's `"none"`, renamed so `choice?.mode == .none` cannot silently
        /// compare against `Optional.none`.
        public enum Mode: Equatable, Sendable {
            case auto, any, tool(String), noTools
        }

        public var mode: Mode
        public var disableParallelToolUse: Bool

        public init(mode: Mode, disableParallelToolUse: Bool = false) {
            self.mode = mode
            self.disableParallelToolUse = disableParallelToolUse
        }
    }

    public struct Thinking: Equatable, Sendable {
        public enum Mode: Equatable, Sendable {
            /// A fixed budget. Claude Code sends this to models without adaptive thinking.
            case enabled(budgetTokens: Int?)
            /// The model decides how much to think; current Claude Code default.
            case adaptive
            case disabled
            /// A newer type this model does not know; see `raw`.
            case other(String)
        }

        public var mode: Mode
        public var raw: JSONValue

        public init(mode: Mode, raw: JSONValue) {
            self.mode = mode
            self.raw = raw
        }

        /// True when the client wants reasoning at all.
        public var isOn: Bool {
            switch mode {
            case .enabled, .adaptive: return true
            case .disabled, .other: return false
            }
        }

        public var budgetTokens: Int? {
            if case .enabled(let budget) = mode { return budget }
            return nil
        }
    }
}

// MARK: Parsing

extension AnthropicRequest {
    /// Decodes a Messages request body. Throws `AdapterError.malformedRequest` with a reason
    /// that names the field but never repeats its content, since the body holds the user's code
    /// and prompts.
    public static func parse(_ body: Data) throws -> AnthropicRequest {
        let root: JSONValue
        do {
            root = try JSONValue(data: body)
        } catch {
            throw AdapterError.malformedRequest("body is not valid JSON")
        }
        guard let o = root.asObject else { throw bad("body is not a JSON object") }
        guard let model = o["model"]?.asString, !model.isEmpty else { throw bad("model is missing or not a string") }
        guard let rawMessages = o["messages"]?.asArray else { throw bad("messages is missing or not an array") }

        var request = AnthropicRequest(model: model, raw: o)
        request.system = try parseSystem(o["system"])
        request.messages = try rawMessages.enumerated().map { try parseMessage($1, at: $0) }
        request.tools = try parseTools(o["tools"])
        request.toolChoice = try parseToolChoice(o["tool_choice"])
        request.maxTokens = try optional(o["max_tokens"], "max_tokens") { $0.asInt }
        request.temperature = try optional(o["temperature"], "temperature") { $0.asDouble }
        request.topP = try optional(o["top_p"], "top_p") { $0.asDouble }
        request.topK = try optional(o["top_k"], "top_k") { $0.asInt }
        request.stopSequences = try optional(o["stop_sequences"], "stop_sequences") { value in
            value.asArray.flatMap { items in
                let strings = items.compactMap(\.asString)
                return strings.count == items.count ? strings : nil
            }
        } ?? []
        request.thinking = try parseThinking(o["thinking"])
        if let config = o["output_config"], !config.isNull {
            guard config.asObject != nil else { throw bad("output_config is not an object") }
            request.outputConfig = config
        }
        if let metadata = o["metadata"], !metadata.isNull {
            guard let m = metadata.asObject else { throw bad("metadata is not an object") }
            request.metadataUserID = try optional(m["user_id"], "metadata.user_id") { $0.asString }
        }
        request.stream = try optional(o["stream"], "stream") { $0.asBool } ?? false
        return request
    }

    private static func bad(_ reason: String) -> AdapterError { .malformedRequest(reason) }

    /// A missing or null field is nil; a present field of the wrong type is an error.
    private static func optional<T>(_ value: JSONValue?, _ field: String,
                                    _ convert: (JSONValue) -> T?) throws -> T? {
        guard let value, !value.isNull else { return nil }
        guard let converted = convert(value) else { throw bad("\(field) has the wrong type") }
        return converted
    }

    private static func parseSystem(_ value: JSONValue?) throws -> [SystemBlock] {
        guard let value, !value.isNull else { return [] }
        if let text = value.asString { return text.isEmpty ? [] : [SystemBlock(text: text)] }
        guard let items = value.asArray else { throw bad("system is not a string or an array") }
        return try items.enumerated().map { n, item in
            guard let text = item["text"]?.asString else { throw bad("system[\(n)] is not a text block") }
            return SystemBlock(text: text, cacheControl: item["cache_control"])
        }
    }

    private static func parseMessage(_ value: JSONValue, at n: Int) throws -> Message {
        guard value.asObject != nil else { throw bad("messages[\(n)] is not an object") }
        guard let role = value["role"]?.asString.flatMap(Role.init(rawValue:)) else {
            throw bad("messages[\(n)].role is invalid")
        }
        return Message(role: role, content: try parseContent(value["content"], field: "messages[\(n)].content"))
    }

    /// Content may be a string (one text block) or an array of blocks.
    private static func parseContent(_ value: JSONValue?, field: String) throws -> [ContentBlock] {
        guard let value else { throw bad("\(field) is missing") }
        if let text = value.asString { return [.text(text)] }
        guard let items = value.asArray else { throw bad("\(field) is not a string or an array") }
        return try items.enumerated().map { try parseBlock($1, field: "\(field)[\($0)]") }
    }

    private static func parseBlock(_ value: JSONValue, field: String) throws -> ContentBlock {
        guard value.asObject != nil, let type = value["type"]?.asString else {
            throw bad("\(field) is not a typed block")
        }
        func string(_ key: String) throws -> String {
            guard let s = value[key]?.asString else { throw bad("\(field).\(key) is missing or not a string") }
            return s
        }
        switch type {
        case "text":
            return .text(try string("text"))
        case "image":
            guard let source = value["source"], source.asObject != nil else { throw bad("\(field).source is invalid") }
            switch source["type"]?.asString {
            case "base64":
                guard let media = source["media_type"]?.asString, let data = source["data"]?.asString else {
                    throw bad("\(field).source is invalid")
                }
                return .image(mediaType: media, base64: data)
            case "url":
                guard let url = source["url"]?.asString else { throw bad("\(field).source is invalid") }
                return .imageURL(url)
            default:
                return .other(type: type, raw: value)
            }
        case "document":
            return .document(value)
        case "tool_use":
            let input = value["input"] ?? .object(JSONObject())
            return .toolUse(id: try string("id"), name: try string("name"), input: input.isNull ? [:] : input)
        case "tool_result":
            let content: [ContentBlock]
            if let raw = value["content"], !raw.isNull {
                content = try parseContent(raw, field: "\(field).content")
            } else {
                content = []
            }
            let isError = try optional(value["is_error"], "\(field).is_error") { $0.asBool } ?? false
            return .toolResult(toolUseID: try string("tool_use_id"), content: content, isError: isError)
        case "thinking":
            let signature = try optional(value["signature"], "\(field).signature") { $0.asString }
            return .thinking(text: try string("thinking"), signature: signature)
        case "redacted_thinking":
            return .redactedThinking(data: try string("data"))
        default:
            return .other(type: type, raw: value)
        }
    }

    private static func parseTools(_ value: JSONValue?) throws -> [Tool] {
        guard let value, !value.isNull else { return [] }
        guard let items = value.asArray else { throw bad("tools is not an array") }
        return try items.enumerated().map { n, item in
            guard let o = item.asObject, let name = o["name"]?.asString else {
                throw bad("tools[\(n)] has no name")
            }
            var tool = Tool(name: name, raw: o)
            tool.description = try optional(o["description"], "tools[\(n)].description") { $0.asString }
            tool.type = try optional(o["type"], "tools[\(n)].type") { $0.asString }
            if let schema = try optional(o["input_schema"], "tools[\(n)].input_schema", { $0.asObject }) {
                tool.inputSchema = .object(schema)
            }
            return tool
        }
    }

    private static func parseToolChoice(_ value: JSONValue?) throws -> ToolChoice? {
        guard let value, !value.isNull else { return nil }
        guard value.asObject != nil, let type = value["type"]?.asString else { throw bad("tool_choice is invalid") }
        let mode: ToolChoice.Mode
        switch type {
        case "auto": mode = .auto
        case "any": mode = .any
        case "none": mode = .noTools
        case "tool":
            guard let name = value["name"]?.asString else { throw bad("tool_choice.name is missing") }
            mode = .tool(name)
        default: throw bad("tool_choice.type is unknown")
        }
        let parallel = try optional(value["disable_parallel_tool_use"], "tool_choice.disable_parallel_tool_use") {
            $0.asBool
        }
        return ToolChoice(mode: mode, disableParallelToolUse: parallel ?? false)
    }

    private static func parseThinking(_ value: JSONValue?) throws -> Thinking? {
        guard let value, !value.isNull else { return nil }
        guard value.asObject != nil, let type = value["type"]?.asString else { throw bad("thinking is invalid") }
        switch type {
        case "enabled":
            let budget = try optional(value["budget_tokens"], "thinking.budget_tokens") { $0.asInt }
            return Thinking(mode: .enabled(budgetTokens: budget), raw: value)
        case "adaptive": return Thinking(mode: .adaptive, raw: value)
        case "disabled": return Thinking(mode: .disabled, raw: value)
        default: return Thinking(mode: .other(type), raw: value)
        }
    }
}

// MARK: Translator helpers

extension AnthropicRequest {
    /// The system blocks joined with blank lines, for vendors that take one instruction string.
    public var systemText: String {
        system.map(\.text).joined(separator: "\n\n")
    }

    /// `output_config.effort` ("low", "medium", "high", …) when Claude Code sent one.
    public var effort: String? { outputConfig?["effort"]?.asString }

    /// Maps every assistant `tool_use` id to its tool name. A `tool_result` carries only the id,
    /// but OpenAI and Gemini want the function name on the result too.
    public var toolNameByUseID: [String: String] {
        var map: [String: String] = [:]
        for message in messages where message.role == .assistant {
            for case .toolUse(let id, let name, _) in message.content { map[id] = name }
        }
        return map
    }

    /// Claude Code uses the haiku tier for background work (titles, summaries, quick checks);
    /// routes can serve those with a cheaper model.
    public var isSmallModelRequest: Bool { model.lowercased().contains("haiku") }

    /// The session id inside `metadata.user_id`, accepted only as a short token of letters,
    /// digits, `-` and `_`. Claude Code sends either a JSON string with a `session_id` member or,
    /// in older versions, `user_<hash>_account_<uuid>_session_<uuid>`.
    public var sessionID: String? {
        guard let userID = metadataUserID else { return nil }
        var candidate: String?
        if userID.hasPrefix("{"), let parsed = try? JSONValue(parsing: userID) {
            candidate = parsed["session_id"]?.asString
        } else if let range = userID.range(of: "_session_", options: .backwards) {
            candidate = String(userID[range.upperBound...])
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard let id = candidate, (1...128).contains(id.count),
              id.unicodeScalars.allSatisfy({ $0.isASCII && allowed.contains($0) })
        else { return nil }
        return id
    }

    /// A stable key for one conversation, used to keep its requests on the same upstream prompt
    /// cache. Derived from the session id when Claude Code sent one, otherwise from the first
    /// user message, which every later request in the conversation repeats. Always 32 lowercase
    /// hex characters: it is a hash, so it can be sent upstream without revealing the session id
    /// or any of the conversation, and is safe in a header or URL.
    public var conversationKey: String {
        let seed: String
        if let session = sessionID {
            seed = "session:" + session
        } else {
            let first = messages.first { $0.role == .user }?.content ?? []
            seed = "first:" + JSONValue.array(first.map(\.json)).serializedString(sortedKeys: true)
        }
        return String(AnthropicWire.sha256Hex(seed).prefix(32))
    }

    /// A rough prompt size: UTF-8 bytes of the text, tool calls and tool definitions divided by
    /// four. Images count as a flat 1600 tokens (Anthropic's figure for a full-size image)
    /// rather than by their base64 size. Good enough for usage estimates, not for billing.
    public var approximateInputTokens: Int {
        var bytes = system.reduce(0) { $0 + $1.text.utf8.count }
        for message in messages { bytes += AnthropicWire.estimatedBytes(message.content) }
        for tool in tools {
            bytes += tool.name.utf8.count + (tool.description?.utf8.count ?? 0) + tool.inputSchema.serialized().count
        }
        return (bytes + 3) / 4
    }

    /// The text blocks of `blocks` joined with newlines; other blocks are skipped. For tool
    /// results sent to vendors that only accept a string.
    public static func joinedText(_ blocks: [ContentBlock]) -> String {
        blocks.compactMap { if case .text(let t) = $0 { return t } else { return nil } }.joined(separator: "\n")
    }
}

/// Small helpers shared by the request model and the stream writer.
enum AnthropicWire {
    static let imageTokenEstimate = 1600

    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func estimatedBytes(_ blocks: [AnthropicRequest.ContentBlock]) -> Int {
        blocks.reduce(0) { total, block in
            switch block {
            case .text(let t): return total + t.utf8.count
            case .thinking(let t, _): return total + t.utf8.count
            case .image, .imageURL: return total + imageTokenEstimate * 4
            case .toolUse(_, let name, let input): return total + name.utf8.count + input.serialized().count
            case .toolResult(_, let content, _): return total + estimatedBytes(content)
            case .redactedThinking(let data): return total + data.utf8.count
            case .document(let raw), .other(_, let raw): return total + raw.serialized().count
            }
        }
    }
}

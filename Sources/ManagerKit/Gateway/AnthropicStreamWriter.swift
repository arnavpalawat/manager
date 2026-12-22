import Foundation

/// Produces Anthropic Messages output for Claude Code from a translator's callbacks, as an SSE
/// stream (`stream: true`) or as one JSON message (`stream: false`).
///
/// The writer owns the content-block bookkeeping so every translator gets it right the same way:
/// a block opens lazily on the first delta of its kind, the open block closes when the kind
/// changes, indices count up from 0, `message_start` goes out exactly once (with zero usage if a
/// delta arrives before `start`), and after `finish` or `fail` every call is ignored. Each method
/// returns the bytes to write now; in non-streaming mode that is empty until `finish` or `fail`,
/// which return the whole body.
public struct AnthropicStreamWriter: Sendable {
    public enum StopReason: String, Equatable, Sendable, Codable {
        case endTurn = "end_turn"
        case maxTokens = "max_tokens"
        case toolUse = "tool_use"
        case stopSequence = "stop_sequence"
        case refusal
    }

    public struct Usage: Equatable, Sendable {
        /// Input tokens not served from the prompt cache, as Anthropic counts them.
        public var inputTokens: Int
        public var outputTokens: Int
        public var cacheReadTokens: Int
        public var cacheCreationTokens: Int

        public init(inputTokens: Int = 0, outputTokens: Int = 0, cacheReadTokens: Int = 0,
                    cacheCreationTokens: Int = 0) {
            self.inputTokens = inputTokens
            self.outputTokens = outputTokens
            self.cacheReadTokens = cacheReadTokens
            self.cacheCreationTokens = cacheCreationTokens
        }
    }

    /// Error types Claude Code understands. Anything else is reported as `api_error`.
    public static let errorStatuses: [String: Int] = [
        "invalid_request_error": 400,
        "authentication_error": 401,
        "billing_error": 402,
        "permission_error": 403,
        "not_found_error": 404,
        "request_too_large": 413,
        "rate_limit_error": 429,
        "api_error": 500,
        "timeout_error": 504,
        "overloaded_error": 529,
    ]

    /// Error messages longer than this are cut; they are shown to the user in the terminal.
    public static let maxErrorMessageLength = 1000

    public let model: String
    public let messageID: String
    public let streaming: Bool

    private enum OpenBlock: Equatable, Sendable {
        case text, thinking
        case toolUse(argumentsWritten: Bool)
    }

    /// Accumulated content, kept only in non-streaming mode.
    private enum Block: Equatable, Sendable {
        case text(String)
        case thinking(String, signature: String?)
        case toolUse(id: String, name: String, arguments: String)
    }

    private var started = false
    public private(set) var isFinished = false
    private var open: OpenBlock?
    private var blockCount = 0
    private var blocks: [Block] = []
    private var sawToolUse = false

    public init(model: String, messageID: String, streaming: Bool) {
        self.model = model
        self.messageID = messageID
        self.streaming = streaming
    }

    // MARK: Reply head

    public var contentType: String { streaming ? "text/event-stream" : "application/json" }

    /// Headers for the reply to Claude Code; `cache-control` keeps proxies from buffering SSE.
    public var responseHeaders: HTTPHeaders {
        var h = HTTPHeaders()
        h.set("content-type", contentType)
        if streaming { h.set("cache-control", "no-cache") }
        return h
    }

    /// True once bytes have gone to Claude Code, after which a failure can no longer change the
    /// HTTP status and must be reported with `fail` inside the stream.
    public var hasSentOutput: Bool { streaming && started }

    /// The HTTP status for an error of `type` reported before any output, in Anthropic's mapping.
    public static func httpStatusForFailure(type: String) -> Int {
        errorStatuses[type] ?? 500
    }

    // MARK: Events

    /// `message_start`. Optional: the first delta sends it with zero usage when this was not
    /// called. Later calls are ignored.
    public mutating func start(inputTokens: Int = 0, cacheReadTokens: Int = 0) -> Data {
        guard !started, !isFinished else { return Data() }
        started = true
        guard streaming else { return Data() }
        let message: JSONValue = [
            "id": .string(messageID), "type": "message", "role": "assistant", "model": .string(model),
            "content": [], "stop_reason": nil, "stop_sequence": nil,
            "usage": ["input_tokens": int(inputTokens), "output_tokens": 0, "cache_creation_input_tokens": 0,
                      "cache_read_input_tokens": int(cacheReadTokens)],
        ]
        return event("message_start", ["type": "message_start", "message": message])
    }

    /// Visible answer text. Empty deltas are ignored, so no empty text block is ever produced
    /// (the API rejects one when Claude Code sends the history back).
    public mutating func text(_ delta: String) -> Data {
        guard !isFinished, !delta.isEmpty else { return Data() }
        var out = begin(.text)
        if streaming {
            out += self.delta(["type": "text_delta", "text": .string(delta)])
        } else if case .text(let soFar) = blocks.last {
            blocks[blocks.count - 1] = .text(soFar + delta)
        }
        return out
    }

    /// Reasoning text. Empty deltas are ignored.
    public mutating func thinking(_ delta: String) -> Data {
        guard !isFinished, !delta.isEmpty else { return Data() }
        var out = begin(.thinking)
        if streaming {
            out += self.delta(["type": "thinking_delta", "thinking": .string(delta)])
        } else if case .thinking(let soFar, let signature) = blocks.last {
            blocks[blocks.count - 1] = .thinking(soFar + delta, signature: signature)
        }
        return out
    }

    /// Attaches a signature to the current thinking block and closes it. With no thinking block
    /// open, an empty one is opened first, since some vendors send a signature without text.
    public mutating func thinkingSignature(_ signature: String) -> Data {
        guard !isFinished, !signature.isEmpty else { return Data() }
        var out = begin(.thinking)
        if streaming {
            out += delta(["type": "signature_delta", "signature": .string(signature)])
            out += event("content_block_stop", ["type": "content_block_stop", "index": int(blockCount - 1)])
        } else if case .thinking(let text, _) = blocks.last {
            blocks[blocks.count - 1] = .thinking(text, signature: signature)
        }
        open = nil
        return out
    }

    /// Opens a tool call. An empty `id` is replaced by one derived from the message id, because
    /// Claude Code matches the tool result to the call by id.
    public mutating func toolUseStart(id: String, name: String) -> Data {
        guard !isFinished else { return Data() }
        var out = ensureStarted()
        out += closeOpen()
        let useID = id.isEmpty ? "toolu_" + Self.token("\(messageID):\(blockCount)") : id
        sawToolUse = true
        open = .toolUse(argumentsWritten: false)
        blockCount += 1
        guard streaming else {
            blocks.append(.toolUse(id: useID, name: name, arguments: ""))
            return out
        }
        out += event("content_block_start", [
            "type": "content_block_start", "index": int(blockCount - 1),
            "content_block": ["type": "tool_use", "id": .string(useID), "name": .string(name), "input": [:]],
        ])
        // Anthropic's own streams open every tool call with an empty partial.
        out += delta(["type": "input_json_delta", "partial_json": ""])
        return out
    }

    /// A piece of the open tool call's JSON arguments. Ignored when no tool call is open.
    public mutating func toolUseArguments(_ partialJSON: String) -> Data {
        guard !isFinished, !partialJSON.isEmpty, case .toolUse = open else { return Data() }
        open = .toolUse(argumentsWritten: true)
        guard streaming else {
            if case .toolUse(let id, let name, let soFar) = blocks.last {
                blocks[blocks.count - 1] = .toolUse(id: id, name: name, arguments: soFar + partialJSON)
            }
            return Data()
        }
        return delta(["type": "input_json_delta", "partial_json": .string(partialJSON)])
    }

    /// Closes the open tool call; a call that received no arguments gets `{}`. Optional: the
    /// next block or `finish` closes it too.
    public mutating func toolUseEnd() -> Data {
        guard !isFinished, case .toolUse = open else { return Data() }
        return closeOpen()
    }

    /// Ends the message. A message that contains a tool call and is reported as `endTurn` is
    /// sent as `toolUse`, since some vendors say "stop" after a function call and Claude Code
    /// then would not run the tool.
    public mutating func finish(stopReason: StopReason, usage: Usage) -> Data {
        guard !isFinished else { return Data() }
        var out = ensureStarted()
        out += closeOpen()
        isFinished = true
        let reason = (sawToolUse && stopReason == .endTurn) ? StopReason.toolUse : stopReason
        guard streaming else { return messageBody(stopReason: reason, usage: usage) }
        out += event("message_delta", [
            "type": "message_delta",
            "delta": ["stop_reason": .string(reason.rawValue), "stop_sequence": nil],
            "usage": ["output_tokens": int(usage.outputTokens), "input_tokens": int(usage.inputTokens),
                      "cache_read_input_tokens": int(usage.cacheReadTokens),
                      "cache_creation_input_tokens": int(usage.cacheCreationTokens)],
        ])
        out += event("message_stop", ["type": "message_stop"])
        return out
    }

    /// Ends the reply with an Anthropic error: an `error` event mid-stream, or the error JSON
    /// body in non-streaming mode (send it with `httpStatusForFailure(type:)`). `message` is
    /// shown to the user and must never contain a credential.
    public mutating func fail(type: String, message: String) -> Data {
        guard !isFinished else { return Data() }
        isFinished = true
        open = nil
        let errorType = Self.errorStatuses[type] == nil ? "api_error" : type
        let text = String(message.prefix(Self.maxErrorMessageLength))
        let body: JSONValue = ["type": "error", "error": ["type": .string(errorType), "message": .string(text)]]
        return streaming ? Self.encode(event: "error", body) : body.serialized()
    }

    /// A keep-alive event for long silences upstream; empty in non-streaming mode or once done.
    public func ping() -> Data {
        guard streaming, !isFinished else { return Data() }
        return Self.encode(event: "ping", ["type": "ping"])
    }

    // MARK: Ids

    /// `msg_` followed by 24 letters and digits derived from `seed`, the shape Anthropic uses.
    public static func makeMessageID(seed: String) -> String { "msg_" + token(seed) }

    public static func makeMessageID(_ uuid: UUID = UUID()) -> String { makeMessageID(seed: uuid.uuidString) }

    static func token(_ seed: String) -> String {
        let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")
        let hex = Array(AnthropicWire.sha256Hex(seed).utf8)
        return String((0..<24).map { n -> Character in
            let pair = String(decoding: hex[(n * 2)..<(n * 2 + 2)], as: UTF8.self)
            return alphabet[Int(UInt8(pair, radix: 16) ?? 0) % alphabet.count]
        })
    }

    // MARK: Bookkeeping

    private mutating func ensureStarted() -> Data { started ? Data() : start() }

    /// Makes a text or thinking block the open one, closing a block of another kind first.
    /// Tool calls open explicitly through `toolUseStart`.
    private mutating func begin(_ kind: OpenBlock) -> Data {
        var out = ensureStarted()
        if open == kind { return out }
        out += closeOpen()
        let block: JSONValue
        if kind == .text {
            blocks.append(.text(""))
            block = ["type": "text", "text": ""]
        } else {
            blocks.append(.thinking("", signature: nil))
            block = ["type": "thinking", "thinking": "", "signature": ""]
        }
        open = kind
        blockCount += 1
        guard streaming else { return out }
        out += event("content_block_start", ["type": "content_block_start", "index": int(blockCount - 1),
                                             "content_block": block])
        return out
    }

    private mutating func closeOpen() -> Data {
        guard let current = open else { return Data() }
        open = nil
        guard streaming else { return Data() }
        var out = Data()
        if current == .toolUse(argumentsWritten: false) {
            out += delta(["type": "input_json_delta", "partial_json": "{}"])
        }
        out += event("content_block_stop", ["type": "content_block_stop", "index": int(blockCount - 1)])
        return out
    }

    private func delta(_ body: JSONValue) -> Data {
        event("content_block_delta", ["type": "content_block_delta", "index": int(blockCount - 1), "delta": body])
    }

    private func event(_ name: String, _ body: JSONValue) -> Data { Self.encode(event: name, body) }

    private static func encode(event name: String, _ body: JSONValue) -> Data {
        SSEEvent(event: name, data: body.serializedString()).encoded
    }

    private func int(_ n: Int) -> JSONValue { .int(Int64(n)) }

    private func messageBody(stopReason: StopReason, usage: Usage) -> Data {
        let content: [JSONValue] = blocks.map { block in
            switch block {
            case .text(let text):
                return ["type": "text", "text": .string(text)]
            case .thinking(let text, let signature):
                return ["type": "thinking", "thinking": .string(text), "signature": .string(signature ?? "")]
            case .toolUse(let id, let name, let arguments):
                // Arguments that are not a JSON object (truncated by max_tokens, or none at
                // all) become `{}` so the message stays valid.
                let input = ((try? JSONValue(parsing: arguments))?.asObject).map(JSONValue.object) ?? [:]
                return ["type": "tool_use", "id": .string(id), "name": .string(name), "input": input]
            }
        }
        let message: JSONValue = [
            "id": .string(messageID), "type": "message", "role": "assistant", "model": .string(model),
            "content": .array(content), "stop_reason": .string(stopReason.rawValue), "stop_sequence": nil,
            "usage": ["input_tokens": int(usage.inputTokens), "output_tokens": int(usage.outputTokens),
                      "cache_creation_input_tokens": int(usage.cacheCreationTokens),
                      "cache_read_input_tokens": int(usage.cacheReadTokens)],
        ]
        return message.serialized()
    }
}

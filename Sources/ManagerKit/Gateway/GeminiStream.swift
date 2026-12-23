import Foundation

// Gemini `streamGenerateContent?alt=sse` reply -> Anthropic Messages output. Each SSE event is
// one `GenerateContentResponse` (wrapped in `{"response": …}` by Code Assist); there is no end
// sentinel, the stream simply ends. All Anthropic event bookkeeping is AnthropicStreamWriter's.

extension GeminiThoughtSignature {
    /// The `signature` of a thought block Gemini never signed. It carries this adapter's prefix,
    /// so the Claude adapter strips it like any other translated thinking, but no backend
    /// segment: `decode` expects `mgr1.gemini.<backend>.` and returns nil for it on both
    /// backends, which the request translator already reads as "no signature to re-attach".
    public static let unsigned = prefix + "none"
}

/// Converts one Gemini reply for Claude Code. Always reads Gemini's streaming reply; the writer
/// produces SSE or a single JSON message depending on what Claude Code asked for.
public struct GeminiStreamTranscoder: StreamTranscoder {
    private var parser = SSEParser()
    private var writer: AnthropicStreamWriter
    private let backend: GeminiBackend
    private let names: GeminiToolNames
    private let signatures: GeminiSignatureCache?

    private var done = false
    private var thoughtOpen = false
    private var lastThoughtSignature: String?
    private var finishReason: String?
    private var usage = AnthropicStreamWriter.Usage()
    private var sawUsage = false
    private var responseID: String?
    private var callCount = 0

    /// - Parameters:
    ///   - names: the request's tool-name table, to map Gemini's function names back.
    ///   - signatures: where thought signatures of function calls are remembered so the next
    ///     request can send them back; nil forgets them.
    public init(model: String, streaming: Bool, backend: GeminiBackend, names: GeminiToolNames,
                signatures: GeminiSignatureCache? = nil,
                messageID: String = AnthropicStreamWriter.makeMessageID()) {
        writer = AnthropicStreamWriter(model: model, messageID: messageID, streaming: streaming)
        self.backend = backend
        self.names = names
        self.signatures = signatures
    }

    public var responseHeaders: HTTPHeaders {
        var headers = writer.responseHeaders
        headers.set("cache-control", "no-cache")
        return headers
    }

    public mutating func feed(_ chunk: Data) -> Data {
        guard !done else { return Data() }
        var out = Data()
        for event in parser.feed(chunk) {
            out += handle(event.data)
            if done { break }
        }
        return out
    }

    public mutating func finish() -> Data {
        guard !done else { return Data() }
        // The Gemini CLI also accepts a last event that is not followed by a blank line.
        var out = feed(Data("\n\n".utf8))
        guard !done else { return out }
        out += closeThought(signature: nil)
        done = true
        parser.reset()
        guard let reason = finishReason else {
            return out + writer.fail(type: "api_error", message: "Gemini ended the reply before finishing it.")
        }
        switch reason {
        case "STOP":
            out += writer.finish(stopReason: .endTurn, usage: usage)
        case "MAX_TOKENS":
            out += writer.finish(stopReason: .maxTokens, usage: usage)
        case "SAFETY", "RECITATION", "PROHIBITED_CONTENT", "BLOCKLIST", "SPII", "IMAGE_SAFETY",
             "IMAGE_PROHIBITED_CONTENT":
            out += writer.text("\n\n[Gemini stopped this reply: \(Self.describe(reason)).]")
            out += writer.finish(stopReason: .refusal, usage: usage)
        case "MALFORMED_FUNCTION_CALL", "UNEXPECTED_TOOL_CALL", "TOO_MANY_TOOL_CALLS", "MISSING_THOUGHT_SIGNATURE":
            out += writer.fail(type: "api_error", message: "Gemini ended the reply early: \(Self.describe(reason)).")
        default:
            // OTHER, LANGUAGE, FINISH_REASON_UNSPECIFIED and reasons newer than this code.
            out += writer.finish(stopReason: .endTurn, usage: usage)
        }
        return out
    }

    public mutating func fail(_ message: String) -> Data {
        guard !done else { return Data() }
        done = true
        parser.reset()
        return writer.fail(type: "api_error", message: "Gemini stream failed: " + GeminiErrors.redact(message))
    }

    // MARK: Events

    private mutating func handle(_ payload: String) -> Data {
        // A malformed event is skipped, as the Gemini CLI does.
        guard var root = try? JSONValue(parsing: payload) else { return Data() }
        if let first = root[0] { root = first }
        guard root.asObject != nil else { return Data() }
        if let error = root["error"], error.asObject != nil {
            done = true
            let rpc = GoogleRPCError(error: error)
            let mapped = GeminiErrors.anthropicError(status: rpc?.code ?? 500, error: rpc)
            return writer.fail(type: mapped.type, message: mapped.message)
        }
        let response = root["response"]?.asObject != nil ? root["response"]! : root
        if responseID == nil {
            responseID = (response["responseId"]?.asString ?? root["traceId"]?.asString).flatMap {
                Self.isSafeID($0) ? $0 : nil
            }
        }
        var out = Data()
        if let metadata = response["usageMetadata"], metadata.asObject != nil {
            usage = Self.usage(metadata)
            if !sawUsage {
                sawUsage = true
                out += writer.start(inputTokens: usage.inputTokens, cacheReadTokens: usage.cacheReadTokens)
            }
        }
        if let block = response["promptFeedback"]?["blockReason"]?.asString {
            done = true
            return out + writer.fail(type: "api_error", message: "Gemini blocked the prompt: \(Self.describe(block)).")
        }
        guard let candidate = response["candidates"]?[0] else { return out }
        for part in candidate["content"]?["parts"]?.asArray ?? [] {
            out += handlePart(part)
        }
        if let reason = candidate["finishReason"]?.asString { finishReason = reason }
        return out
    }

    private mutating func handlePart(_ part: JSONValue) -> Data {
        let signature = part["thoughtSignature"]?.asString.flatMap {
            GeminiThoughtSignature.isPlausible($0) ? $0 : nil
        }
        if part["thought"]?.asBool == true {
            if let signature { lastThoughtSignature = signature }
            guard let text = part["text"]?.asString, !text.isEmpty else { return Data() }
            thoughtOpen = true
            return writer.thinking(text)
        }
        if let call = part["functionCall"], call.asObject != nil {
            var out = closeThought(signature: signature)
            let id: String
            if let given = call["id"]?.asString, Self.isSafeID(given) {
                id = given
            } else {
                id = "toolu_" + AnthropicStreamWriter.token("\(responseID ?? writer.messageID):\(callCount)")
            }
            callCount += 1
            if let signature { signatures?.store(signature, for: id, backend: backend) }
            let arguments = call["args"]?.asObject.map { JSONValue.object($0).serializedString() } ?? "{}"
            out += writer.toolUseStart(id: id, name: names.original(call["name"]?.asString ?? ""))
            out += writer.toolUseArguments(arguments)
            out += writer.toolUseEnd()
            return out
        }
        guard let text = part["text"]?.asString else { return Data() }
        // A signature can arrive on an empty text part; it still ends the thought block.
        var out = closeThought(signature: signature)
        out += writer.text(text)
        return out
    }

    /// Ends an open thought block with this backend's signature, taken from the part that ended
    /// it (where Gemini puts it) or the last one seen on a thought part. Without one (Gemini can
    /// think, write text, and only then sign the call that follows) the block gets
    /// `GeminiThoughtSignature.unsigned`, so Claude Code never stores a thinking block with an
    /// empty signature that a later request to Anthropic would carry.
    private mutating func closeThought(signature: String?) -> Data {
        guard thoughtOpen else { return Data() }
        thoughtOpen = false
        let raw = signature ?? lastThoughtSignature
        let encoded = raw.flatMap { GeminiThoughtSignature.encode($0, backend: backend) }
        return writer.thinkingSignature(encoded ?? GeminiThoughtSignature.unsigned)
    }

    // MARK: Helpers

    /// Anthropic semantics: input excludes cached tokens, output includes thinking.
    static func usage(_ metadata: JSONValue) -> AnthropicStreamWriter.Usage {
        func count(_ key: String) -> Int { max(metadata[key]?.asInt ?? 0, 0) }
        let cached = count("cachedContentTokenCount")
        return AnthropicStreamWriter.Usage(inputTokens: max(count("promptTokenCount") - cached, 0),
                                           outputTokens: count("candidatesTokenCount") + count("thoughtsTokenCount"),
                                           cacheReadTokens: cached)
    }

    /// Ids end up in Claude Code's history and may later be sent to Anthropic, whose tool ids
    /// are limited to this alphabet.
    static func isSafeID(_ s: String) -> Bool {
        (1...128).contains(s.utf8.count) && s.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-")
        }
    }

    /// An upstream enum value made readable; anything outside `A-Z_` is not echoed.
    static func describe(_ reason: String) -> String {
        let plain = !reason.isEmpty && reason.count <= 64
            && reason.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) || $0 == "_" }
        return plain ? reason.lowercased().replacingOccurrences(of: "_", with: " ") : "an unrecognised reason"
    }
}

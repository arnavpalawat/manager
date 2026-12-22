import Foundation

/// Turns an OpenAI Responses SSE stream into Anthropic Messages output for Claude Code.
///
/// Events are recognised by the `type` inside each JSON payload, not by the SSE `event:` name,
/// and every event type or field this does not know (`response.metadata`, `response.in_progress`,
/// `obfuscation`, `sequence_number`, …) is ignored. All block bookkeeping is the writer's; this
/// only decides which writer call each event becomes.
struct OpenAIStreamTranscoder: StreamTranscoder {
    private var parser = SSEParser()
    private var writer: AnthropicStreamWriter
    private let backend: OpenAIBackend
    private let names: OpenAIToolNames

    /// Output items by `output_index`, so `output_item.done` knows whether deltas already
    /// carried the item's content and only writes the full content when they did not.
    private enum ItemState: Equatable {
        case reasoning(lastSummaryIndex: Int?)
        case functionCall(argumentsSeen: Bool)
        case message(textSeen: Bool)
    }

    private var items: [Int: ItemState] = [:]
    /// The function call currently open in the writer; argument deltas for any other are dropped.
    private var openCall: Int?
    private var sawFunctionCall = false
    private var sawRefusal = false
    private var isDone = false

    init(model: String, streaming: Bool, backend: OpenAIBackend, names: OpenAIToolNames,
         messageID: String = AnthropicStreamWriter.makeMessageID()) {
        writer = AnthropicStreamWriter(model: model, messageID: messageID, streaming: streaming)
        self.backend = backend
        self.names = names
    }

    var responseHeaders: HTTPHeaders {
        var h = writer.responseHeaders
        h.set("cache-control", "no-cache")
        return h
    }

    mutating func feed(_ chunk: Data) -> Data {
        var out = Data()
        for event in parser.feed(chunk) where !isDone {
            guard let payload = try? JSONValue(parsing: event.data), payload.asObject != nil else { continue }
            out += handle(payload)
        }
        return out
    }

    /// A last event that ended without its blank line is still complete JSON when the server
    /// simply closed after it, so one is supplied before deciding the stream was cut short.
    mutating func finish() -> Data {
        var out = feed(Data("\n\n".utf8))
        if !isDone {
            isDone = true
            out += writer.fail(type: "api_error", message: "The OpenAI stream ended before the response completed.")
        }
        return out
    }

    mutating func fail(_ message: String) -> Data {
        guard !isDone else { return Data() }
        isDone = true
        return writer.fail(type: "api_error", message: "The OpenAI stream failed: " + OpenAIErrors.sanitize(message))
    }

    // MARK: Events

    private mutating func handle(_ e: JSONValue) -> Data {
        switch e["type"]?.asString {
        case "response.created":
            return writer.start()
        case "response.output_item.added":
            return itemAdded(e["item"], index: e["output_index"]?.asInt ?? -1)
        case "response.reasoning_summary_text.delta":
            return summaryDelta(e["delta"]?.asString ?? "", index: e["output_index"]?.asInt ?? -1,
                                summaryIndex: e["summary_index"]?.asInt ?? 0)
        case "response.function_call_arguments.delta":
            let index = e["output_index"]?.asInt ?? -1
            guard index == openCall, let delta = e["delta"]?.asString, !delta.isEmpty else { return Data() }
            items[index] = .functionCall(argumentsSeen: true)
            return writer.toolUseArguments(delta)
        case "response.output_text.delta":
            items[e["output_index"]?.asInt ?? -1] = .message(textSeen: true)
            return writer.text(e["delta"]?.asString ?? "")
        case "response.refusal.delta":
            sawRefusal = true
            items[e["output_index"]?.asInt ?? -1] = .message(textSeen: true)
            return writer.text(e["delta"]?.asString ?? "")
        case "response.output_item.done":
            return itemDone(e["item"], index: e["output_index"]?.asInt ?? -1)
        case "response.completed":
            isDone = true
            return writer.finish(stopReason: sawFunctionCall ? .toolUse : (sawRefusal ? .refusal : .endTurn),
                                 usage: Self.usage(e["response"]?["usage"]))
        case "response.incomplete":
            isDone = true
            let reason: AnthropicStreamWriter.StopReason
            switch e["response"]?["incomplete_details"]?["reason"]?.asString {
            case "max_output_tokens": reason = .maxTokens
            case "content_filter": reason = .refusal
            default: reason = sawFunctionCall ? .toolUse : .endTurn
            }
            return writer.finish(stopReason: reason, usage: Self.usage(e["response"]?["usage"]))
        case "response.failed":
            isDone = true
            let failure = OpenAIErrors.streamFailure(e["response"]?["error"])
            return writer.fail(type: failure.type, message: failure.message)
        case "error":
            // The error sits either at the top level or under `error`, depending on the server.
            isDone = true
            let failure = OpenAIErrors.streamFailure(e["error"] ?? e)
            return writer.fail(type: failure.type, message: failure.message)
        default:
            return Data()
        }
    }

    private mutating func itemAdded(_ item: JSONValue?, index: Int) -> Data {
        switch item?["type"]?.asString {
        case "reasoning":
            items[index] = .reasoning(lastSummaryIndex: nil)
            return Data()
        case "function_call":
            return openFunctionCall(item, index: index)
        case "message":
            items[index] = .message(textSeen: false)
            return Data()
        default:
            return Data()
        }
    }

    private mutating func openFunctionCall(_ item: JSONValue?, index: Int) -> Data {
        items[index] = .functionCall(argumentsSeen: false)
        openCall = index
        sawFunctionCall = true
        let name = names.claude(item?["name"]?.asString ?? "")
        // Claude Code (and Anthropic, after a failover) only accept ids of letters, digits, `_`
        // and `-`; anything else gets an id from the writer. Either way the same id is later
        // sent back as both the call's and the output's `call_id`, so OpenAI still pairs them.
        let callID = item?["call_id"]?.asString ?? ""
        return writer.toolUseStart(id: OpenAIReasoningSignature.isValidID(callID) ? callID : "", name: name)
    }

    /// Summary parts become one thinking block, separated by a blank line.
    private mutating func summaryDelta(_ delta: String, index: Int, summaryIndex: Int) -> Data {
        guard !delta.isEmpty else { return Data() }
        var out = Data()
        if case .reasoning(let last?)? = items[index], last != summaryIndex {
            out += writer.thinking("\n\n")
        }
        items[index] = .reasoning(lastSummaryIndex: summaryIndex)
        out += writer.thinking(delta)
        return out
    }

    private mutating func itemDone(_ item: JSONValue?, index: Int) -> Data {
        var out = Data()
        switch item?["type"]?.asString {
        case "reasoning":
            // Without streamed deltas, the finished item still carries the whole summary.
            var deltasSeen = false
            if case .reasoning(_?)? = items[index] { deltasSeen = true }
            if !deltasSeen {
                let parts = item?["summary"]?.asArray?.compactMap { $0["text"]?.asString }.filter { !$0.isEmpty } ?? []
                out += writer.thinking(parts.joined(separator: "\n\n"))
            }
            items[index] = nil
            let state = OpenAIReasoningSignature.Item(id: item?["id"]?.asString ?? "",
                                                      encryptedContent: item?["encrypted_content"]?.asString ?? "")
            if let signature = OpenAIReasoningSignature.encode(state, backend: backend) {
                out += writer.thinkingSignature(signature)
            }
        case "function_call":
            if openCall != index { out += openFunctionCall(item, index: index) }
            if case .functionCall(argumentsSeen: false)? = items[index] {
                out += writer.toolUseArguments(item?["arguments"]?.asString ?? "")
            }
            out += writer.toolUseEnd()
            items[index] = nil
            openCall = nil
        case "message":
            if case .message(textSeen: true)? = items[index] {} else {
                for part in item?["content"]?.asArray ?? [] {
                    switch part["type"]?.asString {
                    case "output_text": out += writer.text(part["text"]?.asString ?? "")
                    case "refusal":
                        sawRefusal = true
                        out += writer.text(part["refusal"]?.asString ?? "")
                    default: break
                    }
                }
            }
            items[index] = nil
        default:
            break
        }
        return out
    }

    // MARK: Usage

    /// OpenAI's `input_tokens` includes cached tokens; Anthropic's excludes them and reports the
    /// cached part as `cache_read_input_tokens`. `output_tokens` already includes reasoning.
    static func usage(_ u: JSONValue?) -> AnthropicStreamWriter.Usage {
        let input = max(u?["input_tokens"]?.asInt ?? 0, 0)
        let cached = min(max(u?["input_tokens_details"]?["cached_tokens"]?.asInt ?? 0, 0), input)
        let output = max(u?["output_tokens"]?.asInt ?? 0, 0)
        return AnthropicStreamWriter.Usage(inputTokens: input - cached, outputTokens: output, cacheReadTokens: cached)
    }
}

import CryptoKit
import Foundation

// Anthropic Messages request -> OpenAI Responses API request body. Shared by both OpenAI backends
// (the ChatGPT Codex backend and api.openai.com), which take the same body shape.

// MARK: Backend

/// Which OpenAI service a request goes to. Reasoning state produced by one is not accepted by the
/// other, so the backend is recorded inside every reasoning signature the gateway hands out.
public enum OpenAIBackend: String, Equatable, Sendable {
    /// `chatgpt.com/backend-api/codex`, authenticated by a ChatGPT login made with the Codex CLI.
    case chatGPT = "chatgpt"
    /// `api.openai.com/v1`, authenticated by an API key.
    case apiKey = "api"
}

// MARK: Tool names

/// The per-request table between Claude Code's tool names and the names OpenAI sees.
///
/// OpenAI function names must match `^[A-Za-z0-9_-]{1,64}$`; Claude Code's MCP tool names can be
/// longer or contain other characters. Acceptable names pass through unchanged. Others are
/// sanitised and given a short hash of the original, so the mapping is deterministic: the same
/// request always yields the same table, which lets the reply side rebuild it without state.
struct OpenAIToolNames: Equatable, Sendable {
    static let maxLength = 64
    private static let hashLength = 8

    private(set) var toVendor: [String: String] = [:]
    private(set) var toClaude: [String: String] = [:]

    init() {}

    /// Every tool name the request mentions: definitions, past calls and a forced tool choice.
    init(request: AnthropicRequest) {
        var names = request.tools.filter { !$0.isServerTool }.map(\.name)
        for message in request.messages where message.role == .assistant {
            for case .toolUse(_, let name, _) in message.content { names.append(name) }
        }
        if case .tool(let name)? = request.toolChoice?.mode { names.append(name) }
        self.init(names: names)
    }

    init(names: [String]) {
        for name in names where toVendor[name] == nil {
            let mapped = Self.vendorName(for: name)
            toVendor[name] = mapped
            toClaude[mapped] = name
        }
    }

    func vendor(_ claudeName: String) -> String { toVendor[claudeName] ?? Self.vendorName(for: claudeName) }

    /// A name the model returns that is not in the table is passed through: it can only be a
    /// name OpenAI accepted, so it is already a valid Claude Code name too.
    func claude(_ vendorName: String) -> String { toClaude[vendorName] ?? vendorName }

    static func isAcceptable(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= maxLength && name.unicodeScalars.allSatisfy(isAllowed)
    }

    static func vendorName(for name: String) -> String {
        if isAcceptable(name) { return name }
        let cleaned = String(String.UnicodeScalarView(name.unicodeScalars.map { isAllowed($0) ? $0 : "_" }))
        let stem = String(cleaned.prefix(maxLength - hashLength - 1))
        let hash = String(AnthropicWire.sha256Hex("tool:" + name).prefix(hashLength))
        return (stem.isEmpty ? "tool" : stem) + "_" + hash
    }

    private static func isAllowed(_ s: Unicode.Scalar) -> Bool {
        s.isASCII && (CharacterSet.alphanumerics.contains(s) || s == "_" || s == "-")
    }
}

// MARK: Reasoning signatures

/// Carries an OpenAI reasoning item through Claude Code inside an Anthropic thinking block's
/// `signature`. Claude Code stores the signature and sends it back verbatim, so the next request
/// can replay the item and the model keeps its chain of thought across tool calls.
///
/// Format: `mgr1.openai.` + base64url(JSON `{"b": backend, "id": item id, "ec": encrypted
/// content}`). A signature without this prefix (a real Claude signature, or Gemini's) or with
/// the other backend's kind is not ours to replay and is dropped.
enum OpenAIReasoningSignature {
    static let prefix = "mgr1.openai."
    /// Encrypted reasoning observed live is a few kilobytes; anything far beyond is not ours.
    static let maxLength = 1 << 21

    struct Item: Equatable, Sendable {
        var id: String
        var encryptedContent: String
    }

    static func encode(_ item: Item, backend: OpenAIBackend) -> String? {
        guard isValidID(item.id), isValidEncrypted(item.encryptedContent) else { return nil }
        let payload: JSONValue = ["b": .string(backend.rawValue), "id": .string(item.id),
                                  "ec": .string(item.encryptedContent)]
        return prefix + base64URL(payload.serialized())
    }

    static func decode(_ signature: String, backend: OpenAIBackend) -> Item? {
        guard signature.hasPrefix(prefix), signature.utf8.count <= maxLength,
              let data = fromBase64URL(String(signature.dropFirst(prefix.count))),
              let payload = try? JSONValue(data: data),
              payload["b"]?.asString == backend.rawValue,
              let id = payload["id"]?.asString, isValidID(id),
              let encrypted = payload["ec"]?.asString, isValidEncrypted(encrypted)
        else { return nil }
        return Item(id: id, encryptedContent: encrypted)
    }

    /// Item ids are short tokens such as `rs_0cc0ab…`.
    static func isValidID(_ id: String) -> Bool {
        (1...256).contains(id.utf8.count) && id.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-")
        }
    }

    /// Encrypted content is a base64 or base64url token (Fernet, observed `gAAAAAB…`).
    static func isValidEncrypted(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= maxLength && s.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_=+/".unicodeScalars.contains($0))
        }
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func fromBase64URL(_ s: String) -> Data? {
        var b64 = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        return Data(base64Encoded: b64)
    }
}

// MARK: Request body

/// Builds the Responses API body. Pure: everything it needs is passed in.
enum OpenAIRequest {
    /// `max_output_tokens` also counts reasoning tokens, while Claude Code sizes `max_tokens` for
    /// visible output only; a small value would end the reply before any visible text.
    static let minOutputTokens = 16384

    static let documentPlaceholder = "[A document was attached here but omitted: this model cannot read documents.]"
    static let imagePlaceholder = "[An image was attached here but omitted: its format is not supported.]"
    static let missingResult = "[no result]"
    static let toolErrorPrefix = "[tool error] "

    /// Image types the Responses API accepts inline.
    static let imageTypes: Set<String> = ["image/png", "image/jpeg", "image/gif", "image/webp"]

    static func body(for request: AnthropicRequest, model: String, backend: OpenAIBackend,
                     names: OpenAIToolNames) -> JSONValue {
        var o = JSONObject()
        o["model"] = .string(model)
        o["stream"] = true
        o["store"] = false
        let instructions = request.systemText
        if !instructions.isEmpty { o["instructions"] = .string(instructions) }
        o["input"] = .array(input(for: request, backend: backend, names: names))

        let tools = request.tools.filter { !$0.isServerTool }
        if !tools.isEmpty {
            o["tools"] = .array(tools.map { tool in
                var t: JSONObject = ["type": "function", "name": .string(names.vendor(tool.name))]
                if let description = tool.description { t["description"] = .string(description) }
                t["strict"] = false
                t["parameters"] = tool.inputSchema
                return .object(t)
            })
            o["tool_choice"] = toolChoice(request.toolChoice, tools: tools, names: names)
            o["parallel_tool_calls"] = .bool(!(request.toolChoice?.disableParallelToolUse ?? false))
        }

        let small = request.isSmallModelRequest
        o["reasoning"] = ["effort": .string(effort(for: request, small: small)), "summary": "auto"]
        o["include"] = ["reasoning.encrypted_content"]
        o["prompt_cache_key"] = .string(request.conversationKey)
        if let max = maxOutputTokens(request.maxTokens) { o["max_output_tokens"] = .int(Int64(max)) }
        return .object(o)
    }

    static func maxOutputTokens(_ maxTokens: Int?) -> Int? {
        maxTokens.map { max($0, minOutputTokens) }
    }

    /// Maps Anthropic's thinking settings to a reasoning effort. An explicit `output_config`
    /// effort wins; background (haiku-tier) requests always think as little as possible.
    static func effort(for request: AnthropicRequest, small: Bool) -> String {
        if small { return "low" }
        switch request.effort {
        case "low", "medium", "high", "xhigh": return request.effort ?? "medium"
        case "max": return "xhigh"
        default: break
        }
        switch request.thinking?.mode {
        case .enabled(let budget)?:
            guard let budget else { return "medium" }
            if budget < 4000 { return "low" }
            return budget < 16000 ? "medium" : "high"
        case .adaptive?: return "medium"
        case .disabled?, .other?, nil: return "low"
        }
    }

    static func toolChoice(_ choice: AnthropicRequest.ToolChoice?, tools: [AnthropicRequest.Tool],
                           names: OpenAIToolNames) -> JSONValue {
        switch choice?.mode {
        case .auto?, nil: return "auto"
        case .any?: return "required"
        case .noTools?: return "none"
        case .tool(let name)?:
            // A forced tool that was filtered out (a server tool) cannot be forced here.
            guard tools.contains(where: { $0.name == name }) else { return "auto" }
            return ["type": "function", "name": .string(names.vendor(name))]
        }
    }

    // MARK: Input items

    /// Walks the conversation into Responses input items.
    ///
    /// OpenAI wants each tool result as its own `function_call_output` item, after the call and
    /// before the next user text, and rejects a call that never gets an output. So a user message
    /// is split into all of its outputs first (in order), then calls still waiting for an output
    /// get a synthesised `[no result]`, then the message's remaining content.
    static func input(for request: AnthropicRequest, backend: OpenAIBackend, names: OpenAIToolNames) -> [JSONValue] {
        var items: [JSONValue] = []
        var pending: [String] = []          // call ids still waiting for an output, in call order
        var answered = Set<String>()
        var called = Set<String>()

        func synthesiseMissing() {
            for id in pending where !answered.contains(id) {
                items.append(["type": "function_call_output", "call_id": .string(id),
                              "output": .string(missingResult)])
                answered.insert(id)
            }
            pending = []
        }

        for message in request.messages {
            switch message.role {
            case .assistant:
                synthesiseMissing()
                var text: [JSONValue] = []
                func flushText() {
                    guard !text.isEmpty else { return }
                    items.append(["type": "message", "role": "assistant", "content": .array(text)])
                    text = []
                }
                for block in message.content {
                    switch block {
                    case .text(let t) where !t.isEmpty:
                        text.append(["type": "output_text", "text": .string(t)])
                    case .thinking(let thought, let signature?):
                        guard let item = OpenAIReasoningSignature.decode(signature, backend: backend) else { continue }
                        flushText()
                        let summary: [JSONValue] = thought.isEmpty ? [] : [["type": "summary_text",
                                                                           "text": .string(thought)]]
                        items.append(["type": "reasoning", "id": .string(item.id), "summary": .array(summary),
                                      "encrypted_content": .string(item.encryptedContent)])
                    case .toolUse(let id, let name, let input):
                        flushText()
                        items.append(["type": "function_call", "call_id": .string(id),
                                      "name": .string(names.vendor(name)),
                                      "arguments": .string(input.serializedString())])
                        if called.insert(id).inserted { pending.append(id) }
                    default:
                        // Foreign or unsigned thinking, redacted thinking, server tool blocks,
                        // images and unknown blocks have no OpenAI assistant equivalent.
                        continue
                    }
                }
                flushText()
            case .user:
                var parts: [JSONValue] = []
                for block in message.content {
                    if case .toolResult(let id, let content, let isError) = block {
                        let output = toolOutput(content, isError: isError)
                        if called.contains(id), !answered.contains(id) {
                            items.append(["type": "function_call_output", "call_id": .string(id), "output": output])
                            answered.insert(id)
                        } else {
                            // A result with no call before it would be rejected; keep its text.
                            let text = AnthropicRequest.joinedText(content)
                            parts.append(inputText("[tool result] " + (isError ? toolErrorPrefix : "") + text))
                        }
                    } else {
                        parts += userParts(block)
                    }
                }
                synthesiseMissing()
                if !parts.isEmpty {
                    items.append(["type": "message", "role": "user", "content": .array(parts)])
                }
            }
        }
        synthesiseMissing()
        return items
    }

    /// A string, or a list of parts when the result carries images (which a string cannot).
    static func toolOutput(_ content: [AnthropicRequest.ContentBlock], isError: Bool) -> JSONValue {
        let prefix = isError ? toolErrorPrefix : ""
        let parts = content.flatMap(userParts)
        let hasImage = parts.contains { $0["type"]?.asString == "input_image" }
        guard hasImage else {
            let text = parts.compactMap { $0["text"]?.asString }.joined(separator: "\n")
            return .string(prefix + text)
        }
        return .array(isError ? [inputText(toolErrorPrefix.trimmingCharacters(in: .whitespaces))] + parts : parts)
    }

    /// Content a user turn (or a tool result) can carry: text, images, documents as placeholders.
    static func userParts(_ block: AnthropicRequest.ContentBlock) -> [JSONValue] {
        switch block {
        case .text(let t):
            return t.isEmpty ? [] : [inputText(t)]
        case .image(let mediaType, let data):
            let type = mediaType.lowercased()
            guard imageTypes.contains(type), !data.isEmpty else { return [inputText(imagePlaceholder)] }
            return [["type": "input_image", "image_url": .string("data:\(type);base64,\(data)")]]
        case .imageURL(let url):
            guard let scheme = URL(string: url)?.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
                return [inputText(imagePlaceholder)]
            }
            return [["type": "input_image", "image_url": .string(url)]]
        case .document(let raw):
            // Plain-text documents are just text; PDFs and others cannot be sent.
            if raw["source"]?["type"]?.asString == "text", let text = raw["source"]?["data"]?.asString {
                return [inputText(text)]
            }
            return [inputText(documentPlaceholder)]
        case .toolResult, .toolUse, .thinking, .redactedThinking, .other:
            return []
        }
    }

    static func inputText(_ text: String) -> JSONValue { ["type": "input_text", "text": .string(text)] }

    /// A stable UUID for one conversation, sent as ChatGPT's `session-id` so its requests share
    /// a prompt cache. Derived from the conversation key, which is already a hash, so it reveals
    /// nothing about the conversation.
    static func sessionID(conversationKey: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(("session-id:" + conversationKey).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50     // version 5 (name-based, SHA)
        bytes[8] = (bytes[8] & 0x3F) | 0x80     // RFC 4122 variant
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

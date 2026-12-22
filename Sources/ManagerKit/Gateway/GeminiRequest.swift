import Foundation

// Anthropic Messages request -> Gemini `generateContent` request. The same request object serves
// both Google backends; only the envelope around it differs, and that lives in `GeminiAdapter`.
// The history rules enforced here are the ones the Gemini CLI enforces before every call
// (historyHardening.ts and geminiChat.ts), because the API answers 400 when any is broken.

// MARK: Backend

/// Which Google endpoint serves a Gemini account. Both speak the same content format but differ
/// in URL, envelope and auth, and a thought signature issued by one is rejected by the other.
public enum GeminiBackend: String, Equatable, Sendable {
    /// generativelanguage.googleapis.com with an API key.
    case apiKey = "api"
    /// cloudcode-pa.googleapis.com with a Google login made by the Gemini CLI.
    case codeAssist = "ca"
}

// MARK: Thought signatures

/// Gemini's opaque reasoning state ("thought signature") carried through Claude Code inside the
/// `signature` of an Anthropic thinking block. Claude Code returns thinking blocks verbatim, so
/// the prefix tells this adapter its own blocks apart from real Claude signatures and from the
/// OpenAI adapter's, which must never be sent to Google. The backend is part of the prefix
/// because signatures do not carry over between the API-key and Code Assist backends.
public enum GeminiThoughtSignature {
    public static let prefix = "mgr1.gemini."
    /// What the Gemini CLI sends when it has no real signature for a function call
    /// (`SYNTHETIC_THOUGHT_SIGNATURE` in historyHardening.ts).
    public static let skipValidator = "skip_thought_signature_validator"
    /// Real signatures are a few kilobytes; anything far larger is not one.
    public static let maxLength = 256 * 1024

    /// The Anthropic `signature` value for a Gemini signature; nil when `signature` is not
    /// plausibly one.
    public static func encode(_ signature: String, backend: GeminiBackend) -> String? {
        guard isPlausible(signature) else { return nil }
        let base64 = Data(signature.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return prefix + backend.rawValue + "." + base64
    }

    /// The Gemini signature inside an Anthropic `signature`, or nil when the value was not
    /// produced by `encode` for `backend` (a Claude signature, another vendor's, the other
    /// Google backend's, or garbage).
    public static func decode(_ value: String, backend: GeminiBackend) -> String? {
        let head = prefix + backend.rawValue + "."
        guard value.hasPrefix(head), value.utf8.count <= maxLength * 2 else { return nil }
        var base64 = String(value.dropFirst(head.count))
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64), let decoded = String(data: data, encoding: .utf8),
              isPlausible(decoded)
        else { return nil }
        return decoded
    }

    /// Signatures are base64 (standard or URL-safe); the CLI's sentinel also fits this set.
    static func isPlausible(_ s: String) -> Bool {
        guard !s.isEmpty, s.utf8.count <= maxLength else { return false }
        return s.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "+"), UInt8(ascii: "/"),
                 UInt8(ascii: "="), UInt8(ascii: "-"), UInt8(ascii: "_"):
                return true
            default:
                return false
            }
        }
    }
}

// MARK: Tool names

/// Gemini function names must start with a letter or underscore and use only `a-zA-Z0-9_.:-`, at
/// most 128 characters. Claude Code's names (including MCP names such as `mcp__server__tool`)
/// usually qualify and are sent unchanged; any that do not are rewritten deterministically and
/// mapped back when Gemini calls them. One table is built per request from every name the
/// request mentions, so the reply can be mapped back without any shared state.
public struct GeminiToolNames: Equatable, Sendable {
    public static let maxLength = 128

    private var toGemini: [String: String] = [:]
    private var toOriginal: [String: String] = [:]

    public init<Names: Sequence>(_ names: Names) where Names.Element == String {
        for name in names where toGemini[name] == nil {
            let mapped = Self.geminiName(for: name)
            toGemini[name] = mapped
            if toOriginal[mapped] == nil { toOriginal[mapped] = name }
        }
    }

    /// Every tool name in the request: declared tools, tool calls in the history and a forced
    /// `tool_choice`.
    public init(request: AnthropicRequest) {
        var names = request.tools.filter { !$0.isServerTool }.map(\.name)
        for message in request.messages {
            for case .toolUse(_, let name, _) in message.content { names.append(name) }
        }
        if case .tool(let name)? = request.toolChoice?.mode { names.append(name) }
        self.init(names)
    }

    /// The name to send to Gemini.
    public func gemini(_ original: String) -> String { toGemini[original] ?? Self.geminiName(for: original) }

    /// The Claude Code name for a function Gemini called; names not in the table are returned
    /// unchanged.
    public func original(_ gemini: String) -> String { toOriginal[gemini] ?? gemini }

    public static func isValid(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, name.unicodeScalars.count <= maxLength,
              first == "_" || isASCIILetter(first)
        else { return false }
        return name.unicodeScalars.allSatisfy(isAllowed)
    }

    /// Valid names are kept. Others have every disallowed character replaced by `_`, a leading
    /// `_` added when they do not start with a letter or underscore, and an 8-hex-digit hash of
    /// the original appended, so two names that sanitise alike still differ.
    public static func geminiName(for name: String) -> String {
        guard !isValid(name) else { return name }
        var sanitized = String(String.UnicodeScalarView(name.unicodeScalars.map { isAllowed($0) ? $0 : "_" }))
        if let first = sanitized.unicodeScalars.first, first == "_" || isASCIILetter(first) {
            // Already starts correctly.
        } else {
            sanitized = "_" + sanitized
        }
        let suffix = "_" + String(AnthropicWire.sha256Hex(name).prefix(8))
        return String(sanitized.prefix(maxLength - suffix.count)) + suffix
    }

    private static func isASCIILetter(_ s: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(s) || ("A"..."Z").contains(s)
    }

    private static func isAllowed(_ s: Unicode.Scalar) -> Bool {
        isASCIILetter(s) || ("0"..."9").contains(s) || "_.:-".unicodeScalars.contains(s)
    }
}

// MARK: Schema fallback

/// Tool input schemas normally go to Gemini untouched as `parametersJsonSchema`. Which JSON
/// Schema keywords the servers reject inside it is not documented, so this keeps a fallback that
/// reduces a schema to the keywords of the SDK's `Schema` type (an allow-list), for adapters
/// that opt in.
public enum GeminiSchema {
    /// Keywords of `Schema` in @google/genai that are copied as they are.
    static let passthroughKeys: Set<String> = [
        "default", "description", "example", "format", "maxItems", "maxLength", "maxProperties", "maximum",
        "minItems", "minLength", "minProperties", "minimum", "nullable", "pattern", "propertyOrdering", "title",
    ]

    public static func sanitized(_ schema: JSONValue) -> JSONValue {
        guard let object = schema.asObject else { return ["type": "object", "properties": [:]] }
        return .object(sanitize(object, depth: 0))
    }

    private static func sanitize(_ object: JSONObject, depth: Int) -> JSONObject {
        guard depth < JSONValue.maxDepth else { return JSONObject() }
        var out = JSONObject()
        var alternatives: [JSONValue] = []
        for (key, value) in object {
            switch key {
            case "type":
                if let type = value.asString {
                    out["type"] = .string(type)
                } else if let types = value.asArray?.compactMap(\.asString) {
                    // `["string", "null"]` becomes `type: string, nullable: true`.
                    if let first = types.first(where: { $0 != "null" }) { out["type"] = .string(first) }
                    if types.contains("null") { out["nullable"] = true }
                }
            case "properties":
                guard let properties = value.asObject else { continue }
                out["properties"] = .object(JSONObject(properties.compactMap { name, sub in
                    sub.asObject.map { (name, JSONValue.object(sanitize($0, depth: depth + 1))) }
                }))
            case "items":
                if let item = value.asObject ?? value[0]?.asObject {
                    out["items"] = .object(sanitize(item, depth: depth + 1))
                }
            case "anyOf", "oneOf":
                for case .object(let sub) in value.asArray ?? [] {
                    alternatives.append(.object(sanitize(sub, depth: depth + 1)))
                }
            case "enum":
                if let items = value.asArray, !items.isEmpty, items.allSatisfy({ $0.asString != nil }) {
                    out["enum"] = value
                }
            case "const":
                if object["enum"] == nil, let s = value.asString { out["enum"] = [.string(s)] }
            case "required":
                let names = value.asArray?.compactMap(\.asString) ?? []
                if !names.isEmpty { out["required"] = .array(names.map(JSONValue.string)) }
            default:
                if passthroughKeys.contains(key) { out[key] = value }
            }
        }
        if !alternatives.isEmpty { out["anyOf"] = .array(alternatives) }
        // `required` may only name properties that exist, or the API rejects the declaration.
        if let required = out["required"]?.asArray {
            let known = out["properties"]?.asObject
            let kept = required.filter { name in known.map { $0[name.asString ?? ""] != nil } ?? false }
            out["required"] = kept.isEmpty ? nil : .array(kept)
        }
        return out
    }
}

// MARK: Request

/// Builds the Gemini request object (`contents`, `systemInstruction`, `tools`, `toolConfig`,
/// `generationConfig`) for one Anthropic request.
public enum GeminiRequest {
    public static let maxOutputTokens = 65536
    /// Gemini rejects more stop sequences than this.
    public static let maxStopSequences = 5
    public static let defaultThinkingBudget = 8192
    public static let thinkingBudgetRange = 128...24576
    /// What a tool call with no result in the history is answered with.
    public static let missingResult: JSONValue = ["error": "no result"]
    static let supportedImageTypes: Set<String> = ["image/png", "image/jpeg", "image/webp", "image/heic", "image/heif"]

    /// - Parameters:
    ///   - knownSignature: the thought signature this backend issued for a tool call id, if
    ///     remembered; it is re-attached to that call in the history.
    public static func body(_ request: AnthropicRequest, model: String, backend: GeminiBackend,
                            names: GeminiToolNames, sanitizeSchemas: Bool = false,
                            knownSignature: (String) -> String? = { _ in nil }) -> JSONObject {
        var body = JSONObject()
        let turns = contents(request, backend: backend, names: names, knownSignature: knownSignature)
        body["contents"] = .array(turns.map(\.json))
        let system = request.system.map(\.text).filter { !$0.isEmpty }
        if !system.isEmpty {
            body["systemInstruction"] = ["parts": .array(system.map { ["text": .string($0)] })]
        }
        let declarations = request.tools.filter { !$0.isServerTool }.map { tool -> JSONValue in
            var o: JSONObject = ["name": .string(names.gemini(tool.name))]
            if let description = tool.description, !description.isEmpty { o["description"] = .string(description) }
            o["parametersJsonSchema"] = sanitizeSchemas ? GeminiSchema.sanitized(tool.inputSchema) : tool.inputSchema
            return .object(o)
        }
        if !declarations.isEmpty {
            body["tools"] = [["functionDeclarations": .array(declarations)]]
            if let choice = request.toolChoice { body["toolConfig"] = toolConfig(choice.mode, names: names) }
        }
        body["generationConfig"] = .object(generationConfig(request, model: model))
        return body
    }

    static func toolConfig(_ mode: AnthropicRequest.ToolChoice.Mode, names: GeminiToolNames) -> JSONValue {
        let config: JSONObject
        switch mode {
        case .auto: config = ["mode": "AUTO"]
        case .any: config = ["mode": "ANY"]
        case .noTools: config = ["mode": "NONE"]
        case .tool(let name): config = ["mode": "ANY", "allowedFunctionNames": [.string(names.gemini(name))]]
        }
        return ["functionCallingConfig": .object(config)]
    }

    static func generationConfig(_ request: AnthropicRequest, model: String) -> JSONObject {
        var config = JSONObject()
        if let maxTokens = request.maxTokens {
            config["maxOutputTokens"] = .int(Int64(min(max(maxTokens, 1), maxOutputTokens)))
        }
        if let temperature = request.temperature { config["temperature"] = .double(temperature) }
        if let topP = request.topP { config["topP"] = .double(topP) }
        if let topK = request.topK { config["topK"] = .int(Int64(topK)) }
        let stops = request.stopSequences.filter { !$0.isEmpty }.prefix(maxStopSequences)
        if !stops.isEmpty { config["stopSequences"] = .array(stops.map(JSONValue.string)) }

        let id = model.lowercased()
        let is25 = id.hasPrefix("gemini-2.5")
        var thinking = JSONObject()
        if request.thinking?.isOn == true {
            thinking["includeThoughts"] = true
            if is25 {
                let budget = request.thinking?.budgetTokens ?? defaultThinkingBudget
                let clamped = min(max(budget, thinkingBudgetRange.lowerBound), thinkingBudgetRange.upperBound)
                thinking["thinkingBudget"] = .int(Int64(clamped))
            } else {
                thinking["thinkingLevel"] = "HIGH"
            }
        } else {
            thinking["includeThoughts"] = false
            // 2.5 Pro cannot turn thinking off and rejects a zero budget; Flash can.
            if is25 && id.contains("flash") { thinking["thinkingBudget"] = 0 }
        }
        config["thinkingConfig"] = .object(thinking)
        return config
    }

    // MARK: Contents

    enum Part: Equatable {
        case text(String, signature: String?)
        case inlineData(mimeType: String, data: String)
        case call(id: String, name: String, args: JSONValue, signature: String?)
        case response(id: String, name: String, response: JSONValue)

        var json: JSONValue {
            switch self {
            case .text(let text, let signature):
                var o: JSONObject = ["text": .string(text)]
                if let signature { o["thoughtSignature"] = .string(signature) }
                return .object(o)
            case .inlineData(let mimeType, let data):
                return ["inlineData": ["mimeType": .string(mimeType), "data": .string(data)]]
            case .call(let id, let name, let args, let signature):
                var o: JSONObject = ["functionCall": ["name": .string(name), "args": args, "id": .string(id)]]
                if let signature { o["thoughtSignature"] = .string(signature) }
                return .object(o)
            case .response(let id, let name, let response):
                return ["functionResponse": ["name": .string(name), "response": response, "id": .string(id)]]
            }
        }

        var isCall: Bool { if case .call = self { return true } else { return false } }
        var isResponse: Bool { if case .response = self { return true } else { return false } }
    }

    struct Turn: Equatable {
        var role: String
        var parts: [Part]

        var json: JSONValue { ["role": .string(role), "parts": .array(parts.map(\.json))] }
    }

    static func contents(_ request: AnthropicRequest, backend: GeminiBackend, names: GeminiToolNames,
                         knownSignature: (String) -> String?) -> [Turn] {
        let nameByID = request.toolNameByUseID
        var turns: [Turn] = request.messages.map { message in
            message.role == .assistant
                ? Turn(role: "model", parts: modelParts(message.content, backend: backend, names: names))
                : Turn(role: "user", parts: userParts(message.content, nameByID: nameByID, names: names))
        }
        turns = merged(turns.filter { !$0.parts.isEmpty })
        turns = paired(turns)
        turns = signed(turns, knownSignature: knownSignature)
        if turns.first?.role != "user" {
            turns.insert(Turn(role: "user", parts: [.text("[conversation continues]", signature: nil)]), at: 0)
        }
        return turns
    }

    /// An assistant message. Thinking blocks are not replayed as text (the Gemini CLI strips
    /// thoughts from history too); only a signature this backend issued survives, attached to
    /// the next text or call, where Gemini originally put it.
    private static func modelParts(_ blocks: [AnthropicRequest.ContentBlock], backend: GeminiBackend,
                                   names: GeminiToolNames) -> [Part] {
        var parts: [Part] = []
        var pending: String?
        for block in blocks {
            switch block {
            case .text(let text) where !text.isEmpty:
                parts.append(.text(text, signature: pending))
                pending = nil
            case .toolUse(let id, let name, let input):
                parts.append(.call(id: id, name: names.gemini(name), args: arguments(input), signature: pending))
                pending = nil
            case .thinking(_, let signature):
                pending = signature.flatMap { GeminiThoughtSignature.decode($0, backend: backend) }
            case .text, .image, .imageURL, .document, .toolResult, .redactedThinking, .other:
                // Images and documents cannot be model output; foreign reasoning and server
                // tool blocks mean nothing to Gemini.
                continue
            }
        }
        return parts
    }

    private static func userParts(_ blocks: [AnthropicRequest.ContentBlock], nameByID: [String: String],
                                  names: GeminiToolNames) -> [Part] {
        var parts: [Part] = []
        for block in blocks {
            switch block {
            case .toolResult(let id, let content, let isError):
                let (text, media) = flatten(content)
                if let name = nameByID[id] {
                    let response: JSONValue = isError ? ["error": .string(text)] : ["output": .string(text)]
                    parts.append(.response(id: id, name: names.gemini(name), response: response))
                } else {
                    parts.append(.text(orphanText(text, isError: isError), signature: nil))
                }
                parts += media
            case .thinking, .redactedThinking, .toolUse:
                continue
            default:
                parts += mediaParts(block)
            }
        }
        return parts
    }

    /// A tool result's content as Gemini wants it: one string for the function response, and
    /// images or PDFs as separate parts that follow the responses in the same turn.
    private static func flatten(_ content: [AnthropicRequest.ContentBlock]) -> (String, [Part]) {
        var texts: [String] = []
        var media: [Part] = []
        for block in content {
            for part in mediaParts(block) {
                if case .text(let text, _) = part { texts.append(text) } else { media.append(part) }
            }
        }
        return (texts.joined(separator: "\n"), media)
    }

    /// Text, images and documents. Anything Gemini cannot take becomes a short note so the
    /// model knows something was there.
    private static func mediaParts(_ block: AnthropicRequest.ContentBlock) -> [Part] {
        switch block {
        case .text(let text):
            return text.isEmpty ? [] : [.text(text, signature: nil)]
        case .image(let mediaType, let data):
            guard supportedImageTypes.contains(mediaType.lowercased()) else {
                return [.text("[An image was omitted: Gemini does not accept its format.]", signature: nil)]
            }
            return [.inlineData(mimeType: mediaType.lowercased(), data: data)]
        case .imageURL:
            return [.text("[An image given by URL was omitted: Gemini cannot fetch it.]", signature: nil)]
        case .document(let raw):
            return documentParts(raw)
        case .toolUse, .toolResult, .thinking, .redactedThinking, .other:
            return []
        }
    }

    private static func documentParts(_ raw: JSONValue) -> [Part] {
        let source = raw["source"]
        let title = raw["title"]?.asString.map { "[Document: \($0)]\n" } ?? ""
        switch source?["type"]?.asString {
        case "base64" where source?["media_type"]?.asString?.lowercased() == "application/pdf":
            if let data = source?["data"]?.asString { return [.inlineData(mimeType: "application/pdf", data: data)] }
        case "text":
            if let data = source?["data"]?.asString { return [.text(title + data, signature: nil)] }
        case "content":
            let blocks = source?["content"]?.asArray ?? []
            let text = blocks.compactMap { $0["text"]?.asString }.joined(separator: "\n")
            if !text.isEmpty { return [.text(title + text, signature: nil)] }
        default:
            break
        }
        return [.text("[A document was omitted: Gemini cannot read this kind of document here.]", signature: nil)]
    }

    private static func arguments(_ input: JSONValue) -> JSONValue {
        input.asObject != nil ? input : ["input": input]
    }

    private static func orphanText(_ text: String, isError: Bool) -> String {
        (isError ? "[Error from an earlier tool call]\n" : "[Result of an earlier tool call]\n") + text
    }

    /// Gemini wants strictly alternating roles, so consecutive turns of one role become one.
    private static func merged(_ turns: [Turn]) -> [Turn] {
        var out: [Turn] = []
        for turn in turns {
            if out.last?.role == turn.role {
                out[out.count - 1].parts += turn.parts
            } else {
                out.append(turn)
            }
        }
        return out
    }

    /// Every model turn with function calls must be followed by a user turn that answers all of
    /// them, responses first and in call order. Missing answers are synthesised, and a response
    /// to a call that is not in the turn right before it becomes plain text, since Gemini
    /// rejects an unpaired one.
    private static func paired(_ turns: [Turn]) -> [Turn] {
        var out: [Turn] = []
        var i = 0
        while i < turns.count {
            let turn = turns[i]
            guard turn.role == "model" else {
                out.append(Turn(role: "user", parts: turn.parts.map(textIfResponse)))
                i += 1
                continue
            }
            out.append(turn)
            i += 1
            let calls: [(id: String, name: String)] = turn.parts.compactMap {
                if case .call(let id, let name, _, _) = $0 { return (id, name) } else { return nil }
            }
            guard !calls.isEmpty else { continue }
            var pool: [Part] = []
            var others: [Part] = []
            if i < turns.count, turns[i].role == "user" {
                for part in turns[i].parts {
                    if part.isResponse { pool.append(part) } else { others.append(part) }
                }
                i += 1
            }
            var answers: [Part] = []
            for call in calls {
                let match = pool.firstIndex { part in
                    if case .response(call.id, _, _) = part { return true }
                    return false
                }
                if let n = match {
                    answers.append(pool.remove(at: n))
                } else {
                    answers.append(.response(id: call.id, name: call.name, response: missingResult))
                }
            }
            out.append(Turn(role: "user", parts: answers + pool.map(textIfResponse) + others))
        }
        return merged(out)
    }

    private static func textIfResponse(_ part: Part) -> Part {
        guard case .response(_, _, let response) = part else { return part }
        if let error = response["error"]?.asString { return .text(orphanText(error, isError: true), signature: nil) }
        return .text(orphanText(response["output"]?.asString ?? "", isError: false), signature: nil)
    }

    /// The first function call of every model turn must carry a thought signature or the API
    /// answers 400. A remembered signature for the call wins, then one carried by the thinking
    /// block before it, then the Gemini CLI's sentinel.
    private static func signed(_ turns: [Turn], knownSignature: (String) -> String?) -> [Turn] {
        turns.map { turn in
            guard turn.role == "model" else { return turn }
            var turn = turn
            var first = true
            for n in turn.parts.indices {
                guard case .call(let id, let name, let args, let carried) = turn.parts[n] else { continue }
                let known = knownSignature(id).flatMap { GeminiThoughtSignature.isPlausible($0) ? $0 : nil }
                var signature = known ?? carried
                if first && signature == nil { signature = GeminiThoughtSignature.skipValidator }
                turn.parts[n] = .call(id: id, name: name, args: args, signature: signature)
                first = false
            }
            return turn
        }
    }
}

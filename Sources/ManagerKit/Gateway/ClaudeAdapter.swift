import Foundation

/// Serves Claude Code's requests from a Claude account by relaying them to Anthropic with only
/// the credential changed. Claude Code already speaks Anthropic's API, and Anthropic's gateway
/// guidance asks for `anthropic-version`, `anthropic-beta` and unknown headers and body fields
/// to pass through untouched, so everything else is forwarded as sent and replies (including
/// errors, whose wording Claude Code matches on) are relayed byte for byte.
public struct ClaudeAdapter: VendorAdapter {
    /// The only host this adapter ever talks to. Never derived from the client's request.
    public static let host = "api.anthropic.com"

    public init() {}

    // MARK: Request

    public func upstreamRequest(_ inbound: GatewayRequest, target: ResolvedTarget) throws -> OutboundRequest {
        guard Self.isValidMethod(inbound.method) else { throw AdapterError.unsupported("method not allowed") }
        guard Self.isAllowedPath(inbound.path) else { throw AdapterError.unsupported("path not allowed") }
        if let query = inbound.query, !Self.isValidQuery(query) {
            throw AdapterError.unsupported("query not allowed")
        }
        var text = "https://" + Self.host + inbound.path
        if let query = inbound.query, !query.isEmpty { text += "?" + query }
        // The checks above already keep the host fixed; this re-check guards against a URL parser
        // reading the string differently from the allow-lists.
        guard let url = URL(string: text), url.host == Self.host, url.scheme == "https", url.user == nil else {
            throw AdapterError.unsupported("path not allowed")
        }

        var headers = Self.forwardableHeaders(inbound.headers)
        try Self.applyCredential(target.credential, to: &headers)

        var body = inbound.body
        if inbound.method == "POST", Self.carriesModel(inbound.path) {
            body = Self.strippingForeignThinking(from: body)
            if case .named(let model) = target.model {
                guard TargetModel.isValidName(model) else { throw AdapterError.unsupported("invalid model name") }
                body = try Self.replacingModel(in: body, with: model)
            }
        }
        return OutboundRequest(method: inbound.method, url: url, headers: headers, body: body)
    }

    /// Only Anthropic's API (`/v1/…`) and the account endpoints Claude Code calls (`/api/…`) are
    /// relayed. The character allow-list has no `%`, `?`, `#` or `@`, and dot segments are
    /// refused, so the path can neither smuggle a query nor climb out of its prefix.
    static func isAllowedPath(_ path: String) -> Bool {
        guard path.hasPrefix("/v1/") || path.hasPrefix("/api/"), path.utf8.count <= 2048 else { return false }
        let allowed = path.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-._~/".unicodeScalars.contains($0))
        }
        guard allowed else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0 == "." || $0 == ".." }
    }

    /// RFC 3986 query characters, without `#` and without anything that would need encoding.
    static func isValidQuery(_ query: String) -> Bool {
        let punctuation = "-._~!$&'()*+,;=:@/?%".unicodeScalars
        return query.utf8.count <= 4096 && query.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || punctuation.contains($0))
        }
    }

    static func isValidMethod(_ method: String) -> Bool {
        ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"].contains(method)
    }

    static func carriesModel(_ path: String) -> Bool {
        path == "/v1/messages" || path == "/v1/messages/count_tokens"
    }

    // MARK: Headers

    /// Hop-by-hop and framing headers. The transport frames the outbound body itself and
    /// decodes the reply, so `content-length` and `accept-encoding` from Claude Code would
    /// describe a different message.
    static let droppedHeaders: Set<String> = [
        "host", "content-length", "connection", "keep-alive", "te", "trailer", "transfer-encoding",
        "upgrade", "accept-encoding", "expect",
    ]

    /// Claude Code's headers in their original order, minus hop-by-hop ones (including any that
    /// `Connection` names, as RFC 9110 asks) and any field that could not be written safely.
    static func forwardableHeaders(_ inbound: HTTPHeaders) -> HTTPHeaders {
        let named = Set(inbound.values("connection").flatMap { $0.split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
        return HTTPHeaders(inbound.fields.filter { field in
            let name = field.name.lowercased()
            guard HTTPHeaders.isValidName(field.name), HTTPHeaders.isValidValue(field.value) else { return false }
            return !droppedHeaders.contains(name) && !name.hasPrefix("proxy-") && !named.contains(name)
        })
    }

    static let oauthBeta = "oauth-2025-04-20"

    static func applyCredential(_ credential: Credential, to headers: inout HTTPHeaders) throws {
        switch credential {
        case .claudeOAuth(let token):
            guard isUsableSecret(token) else { throw AdapterError.unsupported("unusable stored credential") }
            headers.remove("x-api-key")
            headers.set("authorization", "Bearer " + token)
        case .claudeKey(let key):
            guard isUsableSecret(key) else { throw AdapterError.unsupported("unusable stored credential") }
            headers.remove("authorization")
            headers.set("x-api-key", key)
            headers = removingBeta(oauthBeta, from: headers)
        case .clientOwn:
            break
        case .openAIKey, .chatGPT, .geminiKey, .geminiOAuth:
            throw AdapterError.unsupported("credential is not for Anthropic")
        }
    }

    /// A secret goes straight into a header, so it must be visible ASCII with no separators.
    static func isUsableSecret(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 4096 && s.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
    }

    /// Removes one entry from every `anthropic-beta` field. The `oauth-2025-04-20` entry marks a
    /// subscription login; sending it with an API key is assumed to be refused or to change
    /// behaviour, so it is removed for `.claudeKey`. That is a reasoned choice that has not been
    /// verified against the live API. Fields that do not contain the entry are left verbatim;
    /// a field that loses it is rejoined with "," and dropped if nothing remains.
    static func removingBeta(_ beta: String, from headers: HTTPHeaders) -> HTTPHeaders {
        var out: [HTTPHeaders.Field] = []
        for field in headers.fields {
            guard field.name.caseInsensitiveCompare("anthropic-beta") == .orderedSame else {
                out.append(field)
                continue
            }
            let entries = field.value.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard entries.contains(where: { $0.lowercased() == beta }) else {
                out.append(field)
                continue
            }
            let kept = entries.filter { !$0.isEmpty && $0.lowercased() != beta }
            if !kept.isEmpty { out.append(HTTPHeaders.Field(name: field.name, value: kept.joined(separator: ","))) }
        }
        return HTTPHeaders(out)
    }

    // MARK: Body

    /// What an assistant message's content becomes when every block in it was foreign thinking.
    /// The API rejects an empty content array, and dropping the message would leave two user
    /// turns in a row (or orphan the tool results that follow), so a short visible placeholder
    /// keeps the turn structure intact.
    static let emptyAssistantPlaceholder = "(no visible reply)"

    /// The prefix the OpenAI and Gemini translators put on every thinking `signature` (and could
    /// put on `redacted_thinking` data) they mint. Anthropic did not issue these and rejects them.
    static let foreignSignaturePrefix = "mgr1."

    /// Removes thinking that Anthropic did not issue from assistant messages. After the route
    /// fails over from OpenAI or Gemini to a Claude account mid-conversation, Claude Code's history
    /// holds thinking blocks signed by our translators (`mgr1.…`) or, from Gemini, with an empty
    /// signature; Anthropic verifies thinking signatures and would refuse the whole request.
    /// Removed: `thinking` blocks whose signature is missing, empty or starts with `mgr1.`, and
    /// `redacted_thinking` blocks whose data starts with `mgr1.`. Real Claude thinking and the
    /// top-level `thinking` config are left alone.
    ///
    /// The common case stays byte-for-byte pass-through: a single scan looks for the marker bytes
    /// first, and only a body containing one is parsed. Even then the original bytes are returned
    /// unless a block was actually removed. When one was, the body is re-serialized through
    /// `JSONValue`, which keeps member order and exact integers but not the original whitespace,
    /// escapes or duplicate keys (and may therefore move some keys); that only ever happens on a
    /// cross-vendor conversation. A thinking block with no `signature` key at all is only noticed
    /// when another marker made the body worth parsing. A body that is not valid JSON is
    /// forwarded unchanged and left for Anthropic to judge.
    static func strippingForeignThinking(from body: Data) -> Data {
        guard containsForeignThinkingMarker(body),
              case .object(var root)? = try? JSONValue(data: body),
              let messages = root["messages"]?.asArray
        else { return body }
        var changed = false
        let cleaned = messages.map { message -> JSONValue in
            guard var object = message.asObject, object["role"]?.asString == "assistant",
                  let content = object["content"]?.asArray else { return message }
            let kept = content.filter { !isForeignThinking($0) }
            guard kept.count != content.count else { return message }
            changed = true
            object["content"] = kept.isEmpty
                ? [["type": "text", "text": .string(emptyAssistantPlaceholder)]]
                : .array(kept)
            return .object(object)
        }
        guard changed else { return body }
        root["messages"] = .array(cleaned)
        return JSONValue.object(root).serialized()
    }

    static func isForeignThinking(_ block: JSONValue) -> Bool {
        switch block["type"]?.asString {
        case "thinking":
            guard let signature = block["signature"]?.asString else { return true }
            return signature.isEmpty || signature.hasPrefix(foreignSignaturePrefix)
        case "redacted_thinking":
            return block["data"]?.asString?.hasPrefix(foreignSignaturePrefix) ?? false
        default:
            return false
        }
    }

    /// True when the bytes contain `mgr1.` anywhere or an empty `"signature"` value (with any JSON
    /// whitespace around the colon). A false positive only costs a parse. A key spelled with
    /// escapes (`"signature"`) would be missed; Claude Code serializes plain keys.
    static func containsForeignThinkingMarker(_ body: Data) -> Bool {
        let marker = Array(foreignSignaturePrefix.utf8)
        let key = Array("\"signature\"".utf8)
        return body.withUnsafeBytes { raw -> Bool in
            let b = raw.bindMemory(to: UInt8.self)
            func matches(_ pattern: [UInt8], at i: Int) -> Bool {
                guard i + pattern.count <= b.count else { return false }
                for n in pattern.indices where b[i + n] != pattern[n] { return false }
                return true
            }
            func skipSpace(_ from: Int) -> Int {
                var i = from
                while i < b.count, b[i] == 0x20 || b[i] == 0x09 || b[i] == 0x0A || b[i] == 0x0D { i += 1 }
                return i
            }
            var i = 0
            while i < b.count {
                switch b[i] {
                case marker[0]:
                    if matches(marker, at: i) { return true }
                case key[0]:
                    if matches(key, at: i) {
                        var j = skipSpace(i + key.count)
                        if j < b.count, b[j] == UInt8(ascii: ":") {
                            j = skipSpace(j + 1)
                            if matches([0x22, 0x22], at: j) { return true }
                        }
                    }
                default:
                    break
                }
                i += 1
            }
            return false
        }
    }

    /// Replaces the value of every top-level `"model"` key and leaves every other byte as sent,
    /// so prompt-cache keys and fields this code does not know about are unaffected. The body is
    /// first checked to be a well-formed JSON object, which lets the scanner below assume valid
    /// JSON. A body without a top-level model gets one inserted after the opening brace.
    static func replacingModel(in body: Data, with model: String) throws -> Data {
        guard (try? JSONSerialization.jsonObject(with: body)) is [String: Any] else {
            throw AdapterError.malformedRequest("request body is not a JSON object")
        }
        let bytes = [UInt8](body)
        guard let spans = topLevelValueSpans(of: "model", in: bytes) else {
            throw AdapterError.malformedRequest("request body is not UTF-8 JSON")
        }
        // The name passed `TargetModel.isValidName`, so it needs no JSON escaping.
        let replacement = Array("\"\(model)\"".utf8)
        var out = bytes
        if spans.values.isEmpty {
            let member = "\"model\":\"\(model)\"" + (spans.memberCount > 0 ? "," : "")
            out.insert(contentsOf: Array(member.utf8), at: spans.objectStart + 1)
            return Data(out)
        }
        for span in spans.values.reversed() { out.replaceSubrange(span, with: replacement) }
        return Data(out)
    }

    struct TopLevelSpans {
        var objectStart: Int
        var memberCount: Int
        var values: [Range<Int>]
    }

    /// Byte ranges of the values of the top-level members called `key` in a JSON object already
    /// known to be valid. Nil when the bytes are not a UTF-8 object (for example UTF-16 JSON).
    static func topLevelValueSpans(of key: String, in b: [UInt8]) -> TopLevelSpans? {
        var i = skipSpace(b, 0)
        if b.count >= 3, b[0] == 0xEF, b[1] == 0xBB, b[2] == 0xBF { i = skipSpace(b, 3) }
        guard i < b.count, b[i] == UInt8(ascii: "{") else { return nil }
        var spans = TopLevelSpans(objectStart: i, memberCount: 0, values: [])
        i += 1
        while true {
            i = skipSpace(b, i)
            guard i < b.count else { return nil }
            if b[i] == UInt8(ascii: "}") { return spans }
            if b[i] == UInt8(ascii: ",") { i += 1; continue }
            guard b[i] == UInt8(ascii: "\""), let keyEnd = endOfString(b, i) else { return nil }
            let name = decodeKey(b[i..<keyEnd])
            i = skipSpace(b, keyEnd)
            guard i < b.count, b[i] == UInt8(ascii: ":") else { return nil }
            let start = skipSpace(b, i + 1)
            guard let end = endOfValue(b, start) else { return nil }
            if name == key { spans.values.append(start..<end) }
            spans.memberCount += 1
            i = end
        }
    }

    private static func skipSpace(_ b: [UInt8], _ from: Int) -> Int {
        var i = from
        while i < b.count, b[i] == 0x20 || b[i] == 0x09 || b[i] == 0x0A || b[i] == 0x0D { i += 1 }
        return i
    }

    /// Index just past the closing quote of the string that opens at `start`.
    private static func endOfString(_ b: [UInt8], _ start: Int) -> Int? {
        var i = start + 1
        while i < b.count {
            if b[i] == UInt8(ascii: "\\") { i += 2; continue }
            if b[i] == UInt8(ascii: "\"") { return i + 1 }
            i += 1
        }
        return nil
    }

    /// Index just past the value that starts at `start`: a string, a nested object or array
    /// (skipped whole, strings inside included), or a bare literal.
    private static func endOfValue(_ b: [UInt8], _ start: Int) -> Int? {
        guard start < b.count else { return nil }
        switch b[start] {
        case UInt8(ascii: "\""):
            return endOfString(b, start)
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            var depth = 0
            var i = start
            while i < b.count {
                switch b[i] {
                case UInt8(ascii: "\""):
                    guard let e = endOfString(b, i) else { return nil }
                    i = e
                    continue
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    depth += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    depth -= 1
                    if depth == 0 { return i + 1 }
                default:
                    break
                }
                i += 1
            }
            return nil
        default:
            var i = start
            while i < b.count, ![UInt8(ascii: ","), UInt8(ascii: "}"), 0x20, 0x09, 0x0A, 0x0D].contains(b[i]) { i += 1 }
            return i > start ? i : nil
        }
    }

    /// A key spelled with escapes (`"model"`) is the same key once decoded.
    private static func decodeKey(_ quoted: ArraySlice<UInt8>) -> String? {
        guard quoted.contains(UInt8(ascii: "\\")) else {
            return String(decoding: quoted.dropFirst().dropLast(), as: UTF8.self)
        }
        return (try? JSONSerialization.jsonObject(with: Data(quoted), options: [.fragmentsAllowed])) as? String
    }

    // MARK: Reply classification

    static let unifiedPrefix = "anthropic-ratelimit-unified-"

    public func outcome(status: Int, headers: HTTPHeaders, errorBody: Data, now: Date) -> UpstreamOutcome {
        switch status {
        case 200..<300:
            return .success
        case 429:
            if let limited = Self.planLimit(headers) { return limited }
            let hasUnified = headers.fields.contains { $0.name.lowercased().hasPrefix(Self.unifiedPrefix) }
            if !hasUnified, let wait = Self.retryAfterSeconds(headers), wait > 60 {
                return .limited(until: now.addingTimeInterval(TimeInterval(wait)))
            }
            return .transient
        case 401:
            return .unauthorized
        case 403:
            return Self.isRevokedLogin(errorBody) ? .unauthorized : .other
        case 408, 409, 500..<600:
            return .transient
        default:
            return .other
        }
    }

    /// A subscription plan limit: the overall unified status, or any window's status, says
    /// `rejected`. The overage status is not a window; it reads `rejected` on plans without
    /// extra usage even while normal use is allowed, so it is not counted.
    static func planLimit(_ headers: HTTPHeaders) -> UpstreamOutcome? {
        var rejectedWindows: [String] = []
        var overall = false
        for field in headers.fields {
            let name = field.name.lowercased()
            guard name.hasPrefix(unifiedPrefix), name.hasSuffix("-status"),
                  field.value.trimmingCharacters(in: .whitespaces).lowercased() == "rejected" else { continue }
            let window = String(name.dropFirst(unifiedPrefix.count).dropLast("-status".count))
            if window.isEmpty {
                overall = true
            } else if !window.hasPrefix("overage") {
                rejectedWindows.append(window)
            }
        }
        guard overall || !rejectedWindows.isEmpty else { return nil }
        if let reset = unixDate(headers[unifiedPrefix + "reset"]) { return .limited(until: reset) }
        let resets = rejectedWindows.compactMap { unixDate(headers[unifiedPrefix + $0 + "-reset"]) }
        return .limited(until: resets.max())
    }

    /// `retry-after` as whole seconds. The HTTP-date form is not used by Anthropic and is
    /// treated as absent.
    static func retryAfterSeconds(_ headers: HTTPHeaders) -> Int? {
        guard let raw = headers["retry-after"]?.trimmingCharacters(in: .whitespaces),
              !raw.isEmpty, raw.utf8.count <= 9, raw.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        return Int(raw)
    }

    /// Anthropic answers a revoked subscription login with 403 `permission_error` rather than
    /// 401; that account cannot serve anything until the user logs in again.
    static func isRevokedLogin(_ body: Data) -> Bool {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let error = obj["error"] as? [String: Any],
              error["type"] as? String == "permission_error",
              let message = (error["message"] as? String)?.lowercased() else { return false }
        return message.contains("oauth") || message.contains("revoked")
    }

    // MARK: Usage

    public func usage(headers: HTTPHeaders, now: Date) -> AccountUsageSample? {
        let windows = ["5h", "7d"].compactMap { label -> UsageWindow? in
            guard let raw = headers[Self.unifiedPrefix + label + "-utilization"]?.trimmingCharacters(in: .whitespaces),
                  let value = Double(raw), value.isFinite else { return nil }
            return UsageWindow(label: label, utilization: value,
                               resetsAt: Self.unixDate(headers[Self.unifiedPrefix + label + "-reset"]))
        }
        return windows.isEmpty ? nil : AccountUsageSample(windows: windows, at: now)
    }

    /// Unix seconds from a header. Values outside 2001...9999 are treated as garbage.
    static func unixDate(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), let value = Double(raw), value.isFinite,
              value >= 978_307_200, value < 253_402_300_800 else { return nil }
        return Date(timeIntervalSince1970: value)
    }

    // MARK: Bodies

    public func transcoder(for inbound: GatewayRequest, target: ResolvedTarget) -> StreamTranscoder? { nil }

    public func errorReply(status: Int, headers: HTTPHeaders, body: Data) -> GatewayReply? { nil }
}

import Foundation

/// Serves Claude Code's Messages requests from an OpenAI account: a ChatGPT subscription login
/// (the Codex backend) or an OpenAI API key. Both speak the Responses API with the same body;
/// only the host and the credential headers differ.
///
/// The ChatGPT backend's behaviour was observed live; the API-key backend is built from the
/// public Responses API and the Codex CLI source and has not been exercised against the real
/// service.
///
/// Holds no state: reasoning items travel inside thinking-block signatures and the tool name
/// table is rebuilt from each request, so nothing has to be remembered between requests.
public final class OpenAIAdapter: VendorAdapter, @unchecked Sendable {
    static let chatGPTURL = URL(string: "https://chatgpt.com/backend-api/codex/responses")!
    static let apiKeyURL = URL(string: "https://api.openai.com/v1/responses")!
    static let userAgent = "Manager-Gateway"

    public init() {}

    // MARK: Request

    public func upstreamRequest(_ inbound: GatewayRequest, target: ResolvedTarget) throws -> OutboundRequest {
        guard inbound.method.uppercased() == "POST", inbound.path == "/v1/messages" else {
            throw AdapterError.unsupported("OpenAI accounts can only serve POST /v1/messages")
        }
        let request = try AnthropicRequest.parse(inbound.body)
        let model = try Self.model(for: request, target: target)

        var headers = HTTPHeaders()
        let url: URL
        let backend: OpenAIBackend
        switch target.credential {
        case .chatGPT(let token, let accountID):
            guard Self.isUsableHeaderValue(token), Self.isUsableHeaderValue(accountID) else {
                throw AdapterError.unsupported("the stored ChatGPT login is not usable; log in again")
            }
            url = Self.chatGPTURL
            backend = .chatGPT
            headers.set("Authorization", "Bearer " + token)
            headers.set("chatgpt-account-id", accountID)
        case .openAIKey(let key):
            guard Self.isUsableHeaderValue(key) else {
                throw AdapterError.unsupported("the stored OpenAI API key is not usable; paste it again")
            }
            url = Self.apiKeyURL
            backend = .apiKey
            headers.set("Authorization", "Bearer " + key)
        default:
            throw AdapterError.unsupported("this account's credential is not an OpenAI credential")
        }
        headers.set("Content-Type", "application/json")
        headers.set("Accept", "text/event-stream")
        headers.set("User-Agent", Self.userAgent)
        if backend == .chatGPT {
            // The backend keys prompt-cache affinity on this; observed optional and harmless.
            headers.set("session-id", OpenAIRequest.sessionID(conversationKey: request.conversationKey).uuidString)
        }
        let names = OpenAIToolNames(request: request)
        let body = OpenAIRequest.body(for: request, model: model, backend: backend, names: names)
        return OutboundRequest(method: "POST", url: url, headers: headers, body: body.serialized())
    }

    /// The vendor model: the target's, or its small model for Claude Code's haiku-tier calls.
    static func model(for request: AnthropicRequest, target: ResolvedTarget) throws -> String {
        guard let name = target.model.name else {
            throw AdapterError.unsupported("OpenAI route targets need a named model such as gpt-5")
        }
        if request.isSmallModelRequest, let small = target.smallModel, TargetModel.isValidName(small) { return small }
        return name
    }

    /// Credential headers must not contain CR, LF or NUL, and must not be empty.
    private static func isUsableHeaderValue(_ s: String) -> Bool {
        !s.isEmpty && HTTPHeaders.isValidValue(s)
    }

    private static func backend(for credential: Credential) -> OpenAIBackend {
        if case .openAIKey = credential { return .apiKey }
        return .chatGPT
    }

    // MARK: Reply head

    public func outcome(status: Int, headers: HTTPHeaders, errorBody: Data, now: Date) -> UpstreamOutcome {
        switch status {
        case 200..<300: return .success
        case 401: return .unauthorized
        case 429:
            let error = OpenAIErrors.parse(errorBody)
            if let code = error.code, OpenAIErrors.quotaCodes.contains(code) { return .limited(until: nil) }
            switch error.type {
            case "usage_limit_reached": return .limited(until: error.resetsAt.map { Date(timeIntervalSince1970: $0) })
            case "usage_not_included": return .unauthorized
            default: return .transient
            }
        case 500..<600: return .transient
        default: return .other
        }
    }

    /// The ChatGPT backend reports both plan windows on every reply, errors included. The API-key
    /// backend sends none of these headers, so it yields nil.
    public func usage(headers: HTTPHeaders, now: Date) -> AccountUsageSample? {
        let windows = ["primary", "secondary"].compactMap { Self.window($0, headers: headers, now: now) }
        return windows.isEmpty ? nil : AccountUsageSample(windows: windows, at: now)
    }

    static func window(_ which: String, headers: HTTPHeaders, now: Date) -> UsageWindow? {
        guard let used = headers["x-codex-\(which)-used-percent"].flatMap(Self.number), used >= 0 else { return nil }
        let minutes = headers["x-codex-\(which)-window-minutes"].flatMap(Self.number)
            .flatMap { $0 > 0 && $0 < 1e7 ? Int($0.rounded()) : nil }
        var resetsAt = headers["x-codex-\(which)-reset-at"].flatMap(Self.number)
            .map { Date(timeIntervalSince1970: $0) }
        if resetsAt == nil, let after = headers["x-codex-\(which)-reset-after-seconds"].flatMap(Self.number),
           after >= 0 {
            resetsAt = now.addingTimeInterval(after)
        }
        let label = minutes.map(windowLabel) ?? which
        return UsageWindow(label: label, utilization: used / 100, resetsAt: resetsAt)
    }

    /// 300 minutes is "5h", 10080 is "7d"; whole days read as days, anything else as hours.
    static func windowLabel(minutes: Int) -> String {
        if minutes >= 1440, minutes % 1440 == 0 { return "\(minutes / 1440)d" }
        return "\(max(1, (minutes + 30) / 60))h"
    }

    private static func number(_ s: String) -> Double? {
        guard let d = Double(s.trimmingCharacters(in: .whitespaces)), d.isFinite else { return nil }
        return d
    }

    // MARK: Reply body

    public func transcoder(for inbound: GatewayRequest, target: ResolvedTarget) -> StreamTranscoder? {
        let request = try? AnthropicRequest.parse(inbound.body)
        let model = request.flatMap { try? Self.model(for: $0, target: target) } ?? target.model.name ?? "openai"
        return OpenAIStreamTranscoder(model: model, streaming: request?.stream ?? true,
                                      backend: Self.backend(for: target.credential),
                                      names: request.map(OpenAIToolNames.init(request:)) ?? OpenAIToolNames())
    }

    public func errorReply(status: Int, headers: HTTPHeaders, body: Data) -> GatewayReply? {
        let error = OpenAIErrors.parse(body)
        let failure = OpenAIErrors.replyFailure(status: status, error: error)
        var replyHeaders = HTTPHeaders()
        if failure.type == "rate_limit_error",
           let seconds = OpenAIErrors.retryAfterSeconds(headers: headers, error: error) {
            replyHeaders.set("retry-after", String(seconds))
        }
        return GatewayReply.error(status: AnthropicStreamWriter.httpStatusForFailure(type: failure.type),
                                  type: failure.type, message: failure.message, headers: replyHeaders)
    }
}

// MARK: Errors

/// Reading OpenAI error bodies and turning them into Anthropic error types and messages.
enum OpenAIErrors {
    /// 429 codes that mean the account's money or quota is gone, not a momentary throttle.
    static let quotaCodes: Set<String> = [
        "spend_limit_reached", "insufficient_quota", "credit_balance_exhausted", "organization_usage_limit_exceeded",
        "api_key_spend_limit_exceeded", "project_spend_limit_exceeded", "organization_spend_limit_exceeded",
    ]

    static let promptTooLong = "prompt is too long: the conversation exceeds this OpenAI model's context window"

    /// The fields the gateway reads from either error shape: `{"detail": "…"}` or
    /// `{"error": {"code", "message", "param", "type", …}}`.
    struct Body: Equatable {
        var code: String?
        var type: String?
        var message: String?
        var resetsAt: Double?
        var resetsInSeconds: Double?
    }

    static func parse(_ data: Data) -> Body {
        guard let root = try? JSONValue(data: data) else { return Body() }
        if let detail = root["detail"]?.asString { return Body(message: detail) }
        return fields(root["error"] ?? root)
    }

    static func fields(_ e: JSONValue?) -> Body {
        Body(code: e?["code"]?.asString, type: e?["type"]?.asString, message: e?["message"]?.asString,
             resetsAt: e?["resets_at"]?.asDouble, resetsInSeconds: e?["resets_in_seconds"]?.asDouble)
    }

    static func isContextLength(_ e: Body) -> Bool {
        if e.code == "context_length_exceeded" { return true }
        let m = e.message?.lowercased() ?? ""
        return m.contains("context window") || m.contains("context length") || m.contains("context_length")
    }

    /// An Anthropic error for a reply that failed before any output was written.
    static func replyFailure(status: Int, error: Body) -> (type: String, message: String) {
        if isContextLength(error) { return ("invalid_request_error", promptTooLong) }
        if error.code == "server_is_overloaded" { return ("overloaded_error", describe(error, "OpenAI is overloaded")) }
        let type: String
        switch status {
        case 400: type = "invalid_request_error"
        case 401: type = "authentication_error"
        case 403: type = "permission_error"
        case 404: type = "not_found_error"
        case 413: type = "request_too_large"
        case 429: type = error.type == "usage_not_included" ? "permission_error" : "rate_limit_error"
        case 529: type = "overloaded_error"
        case 500..<600: type = "api_error"
        case 400..<500: type = "invalid_request_error"
        default: type = "api_error"
        }
        return (type, describe(error, "OpenAI returned HTTP \(status)"))
    }

    /// An Anthropic error for a `response.failed` or `error` event inside the stream.
    static func streamFailure(_ e: JSONValue?) -> (type: String, message: String) {
        let error = fields(e)
        if isContextLength(error) { return ("invalid_request_error", promptTooLong) }
        switch error.code {
        case "rate_limit_exceeded", "slow_down":
            return ("rate_limit_error", describe(error, "OpenAI rate limit reached"))
        case "server_is_overloaded": return ("overloaded_error", describe(error, "OpenAI is overloaded"))
        default: return ("api_error", describe(error, "OpenAI reported an error"))
        }
    }

    /// Whole seconds until a retry is worth it, from `retry-after`, `retry-after-ms`, or the
    /// body's `resets_in_seconds`. HTTP-date values are not used.
    static func retryAfterSeconds(headers: HTTPHeaders, error: Body) -> Int? {
        func seconds(_ d: Double?) -> Int? {
            guard let d, d.isFinite, d >= 0, d < 1e9 else { return nil }
            return Int(d.rounded(.up))
        }
        if let s = seconds(headers["retry-after"].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }) {
            return s
        }
        if let ms = headers["retry-after-ms"].flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
           let s = seconds(ms / 1000) {
            return s
        }
        return seconds(error.resetsInSeconds)
    }

    private static func describe(_ e: Body, _ fallback: String) -> String {
        guard let message = e.message.map(sanitize), !message.isEmpty else { return fallback }
        return fallback + ": " + message
    }

    /// Upstream messages can name organisations, users or keys ("…in organization org-AAA…").
    /// Words that look like an identifier or a secret are replaced before a message is shown,
    /// control characters are removed, and the length is capped.
    static func sanitize(_ message: String) -> String {
        let markers = ["org-", "org_", "user-", "user_", "sk-", "proj_", "proj-", "acct", "bearer", "key-", "sess-"]
        let words = message.split(whereSeparator: { $0.isWhitespace }).map { word -> String in
            let w = String(word)
            let lower = w.lowercased()
            if markers.contains(where: { lower.contains($0) }) { return "[redacted]" }
            if longestTokenRun(w) >= 24 { return "[redacted]" }
            return w
        }
        let joined = words.joined(separator: " ").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return String(String(String.UnicodeScalarView(joined)).prefix(500))
    }

    private static func longestTokenRun(_ s: String) -> Int {
        var best = 0, run = 0
        for c in s.unicodeScalars {
            if c.isASCII, CharacterSet.alphanumerics.contains(c) || c == "-" || c == "_" {
                run += 1
                best = max(best, run)
            } else {
                run = 0
            }
        }
        return best
    }
}

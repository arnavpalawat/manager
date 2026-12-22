import Foundation

// MARK: Adapter

/// Serves Claude Code's Messages requests from a Gemini account: an API key against the public
/// Gemini API, or a Gemini CLI Google login against the Code Assist backend. Does no I/O; the
/// only state is a bounded memory of thought signatures, which Gemini requires back on the
/// function calls it made.
public final class GeminiAdapter: VendorAdapter, @unchecked Sendable {
    public static let apiKeyHost = "generativelanguage.googleapis.com"
    public static let codeAssistHost = "cloudcode-pa.googleapis.com"
    /// The Gemini CLI version named in the Code Assist User-Agent.
    public static let cliVersion = "0.76.0"
    public static let defaultSignatureCapacity = 4096

    /// Reduce tool schemas to the keywords of Gemini's `Schema` type instead of sending them
    /// as they are; see `GeminiSchema`.
    public let sanitizesSchemas: Bool
    let signatures: GeminiSignatureCache

    public convenience init() {
        self.init(sanitizeSchemas: false)
    }

    public init(sanitizeSchemas: Bool, signatureCapacity: Int = GeminiAdapter.defaultSignatureCapacity) {
        sanitizesSchemas = sanitizeSchemas
        signatures = GeminiSignatureCache(capacity: signatureCapacity)
    }

    // MARK: Request

    public func upstreamRequest(_ inbound: GatewayRequest, target: ResolvedTarget) throws -> OutboundRequest {
        guard inbound.method.uppercased() == "POST", inbound.path == "/v1/messages" else {
            throw AdapterError.unsupported("Gemini accounts only serve POST /v1/messages")
        }
        let backend = try Self.backend(for: target.credential)
        let request = try AnthropicRequest.parse(inbound.body)
        guard !request.messages.isEmpty else { throw AdapterError.malformedRequest("messages is empty") }
        let model = try Self.model(for: request, target: target)
        let names = GeminiToolNames(request: request)
        let cache = signatures
        var inner = GeminiRequest.body(request, model: model, backend: backend, names: names,
                                       sanitizeSchemas: sanitizesSchemas,
                                       knownSignature: { cache.signature(for: $0, backend: backend) })
        var headers = HTTPHeaders()
        headers.set("content-type", "application/json")
        headers.set("accept", "text/event-stream")
        switch target.credential {
        case .geminiKey(let key):
            guard Self.isUsableSecret(key) else {
                throw AdapterError.unsupported("the stored Gemini API key is not usable")
            }
            headers.set("x-goog-api-key", key)
            let url = URL(string: "https://\(Self.apiKeyHost)/v1beta/models/\(model):streamGenerateContent?alt=sse")!
            return OutboundRequest(method: "POST", url: url, headers: headers,
                                   body: JSONValue.object(inner).serialized())
        case .geminiOAuth(let token, let project):
            guard Self.isUsableSecret(token) else {
                throw AdapterError.unsupported("the stored Google login is not usable")
            }
            guard Self.isValidProjectID(project) else {
                throw AdapterError.unsupported("the Google login has no usable Cloud project")
            }
            headers.set("authorization", "Bearer " + token)
            headers.set("user-agent", "GeminiCLI/\(Self.cliVersion)/\(model) (darwin; arm64)")
            inner["session_id"] = .string(request.conversationKey)
            let envelope: JSONObject = [
                "model": .string(model), "project": .string(project),
                "user_prompt_id": .string(UUID().uuidString.lowercased()), "request": .object(inner),
            ]
            let url = URL(string: "https://\(Self.codeAssistHost)/v1internal:streamGenerateContent?alt=sse")!
            return OutboundRequest(method: "POST", url: url, headers: headers,
                                   body: JSONValue.object(envelope).serialized())
        default:
            throw AdapterError.unsupported("Gemini accounts need a Gemini API key or a Google login")
        }
    }

    public func transcoder(for inbound: GatewayRequest, target: ResolvedTarget) -> StreamTranscoder? {
        let backend = (try? Self.backend(for: target.credential)) ?? .apiKey
        guard let request = try? AnthropicRequest.parse(inbound.body) else {
            // Unreachable after a successful `upstreamRequest`; still answer in Anthropic's shape.
            return GeminiStreamTranscoder(model: target.model.name ?? "gemini", streaming: true, backend: backend,
                                          names: GeminiToolNames([String]()), signatures: signatures)
        }
        let model = (try? Self.model(for: request, target: target)) ?? request.model
        return GeminiStreamTranscoder(model: model, streaming: request.stream, backend: backend,
                                      names: GeminiToolNames(request: request), signatures: signatures)
    }

    static func backend(for credential: Credential) throws -> GeminiBackend {
        switch credential {
        case .geminiKey: return .apiKey
        case .geminiOAuth: return .codeAssist
        default: throw AdapterError.unsupported("Gemini accounts need a Gemini API key or a Google login")
        }
    }

    /// The route's model, or its small model for Claude Code's haiku-tier background calls.
    static func model(for request: AnthropicRequest, target: ResolvedTarget) throws -> String {
        guard let named = target.model.name else {
            throw AdapterError.unsupported("Gemini targets need a model name; \"as requested\" only works for Claude")
        }
        var model = named
        if request.isSmallModelRequest, let small = target.smallModel { model = small }
        // The id goes into a URL path where ":" starts the method name.
        guard TargetModel.isValidName(model), !model.contains(":") else {
            throw AdapterError.unsupported("the Gemini model name is not valid")
        }
        return model
    }

    /// Keys and tokens go into a header, so only visible ASCII is accepted.
    static func isUsableSecret(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 8192 && s.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7F }
    }

    static func isValidProjectID(_ s: String) -> Bool {
        (1...128).contains(s.utf8.count) && s.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-._:".unicodeScalars.contains($0))
        }
    }

    // MARK: Reply

    /// Follows the Gemini CLI's classification (googleQuotaErrors.ts) so an account is rested
    /// exactly when the CLI would stop retrying it.
    public func outcome(status: Int, headers: HTTPHeaders, errorBody: Data, now: Date) -> UpstreamOutcome {
        if (200..<300).contains(status) { return .success }
        let error = GoogleRPCError(body: errorBody)
        let message = error?.message ?? String(decoding: errorBody.prefix(4096), as: UTF8.self)
        let lower = message.lowercased()
        if status == 401 { return .unauthorized }
        if status == 404 { return .other }
        if status == 403 { return GeminiErrors.isCredentialProblem(error) ? .unauthorized : .other }

        let capacityStatus = [429, 499, 503].contains(status)
        if capacityStatus && GeminiErrors.saysLimitZero(lower) { return .limited(until: nil) }
        if [400, 429, 499].contains(status) && GeminiErrors.saysSpendingCap(lower) { return .limited(until: nil) }
        if status == 400, error?.errorInfo?.reason == "API_KEY_INVALID" { return .unauthorized }

        guard let error, capacityStatus, !error.details.isEmpty else {
            if let delay = GeminiErrors.retryDelayInMessage(message) {
                return delay > GeminiErrors.maxRetryableDelay ? .limited(until: now + delay) : .transient
            }
            if capacityStatus {
                guard GeminiErrors.saysCapacity(message) else { return .transient }
                return .limited(until: now + GeminiErrors.capacityRest)
            }
            return status >= 500 ? .transient : .other
        }

        if error.quotaIDs.contains(where: { $0.contains("PerDay") || $0.contains("Daily") }) {
            return .limited(until: GeminiErrors.nextPacificMidnight(after: now))
        }
        let delay = error.retryDelay
        if let info = error.errorInfo {
            switch info.reason {
            case "MODEL_CAPACITY_EXHAUSTED", "MODEL_CAPACITY_EXCEEDED":
                return .limited(until: now + (delay ?? GeminiErrors.capacityRest))
            case "INSUFFICIENT_G1_CREDITS_BALANCE":
                return .limited(until: nil)
            default:
                break
            }
            if GeminiErrors.isCloudCodeDomain(info.domain) {
                if info.reason == "RATE_LIMIT_EXCEEDED" {
                    guard let delay, delay <= GeminiErrors.maxRetryableDelay else {
                        return .limited(until: delay.map { now + $0 })
                    }
                    return .transient
                }
                if info.reason == "QUOTA_EXHAUSTED" { return .limited(until: delay.map { now + $0 }) }
            }
        }
        if let delay {
            return delay > GeminiErrors.maxRetryableDelay ? .limited(until: now + delay) : .transient
        }
        if error.quotaIDs.contains(where: { $0.contains("PerMinute") }) { return .transient }
        if error.errorInfo?.metadata["quota_limit"]?.contains("PerMinute") == true { return .transient }
        if GeminiErrors.saysCapacity(message) { return .limited(until: now + GeminiErrors.capacityRest) }
        return .transient
    }

    /// Gemini reports quota through a separate endpoint, not reply headers.
    public func usage(headers: HTTPHeaders, now: Date) -> AccountUsageSample? { nil }

    public func errorReply(status: Int, headers: HTTPHeaders, body: Data) -> GatewayReply? {
        let mapped = GeminiErrors.anthropicError(status: status, error: GoogleRPCError(body: body))
        var replyHeaders = HTTPHeaders()
        if let seconds = mapped.retryAfter { replyHeaders.set("retry-after", String(seconds)) }
        return GatewayReply.error(status: AnthropicStreamWriter.httpStatusForFailure(type: mapped.type),
                                  type: mapped.type, message: mapped.message, headers: replyHeaders)
    }
}

// MARK: Signature memory

/// Thought signatures Gemini attached to function calls, by Anthropic tool_use id, so the
/// next request in the conversation can send each one back on its call. Least recently used
/// entries are dropped beyond `capacity`; a forgotten signature only costs reasoning quality,
/// since the sentinel is sent instead.
public final class GeminiSignatureCache: @unchecked Sendable {
    private struct Entry {
        var signature: String
        var backend: GeminiBackend
        var stamp: UInt64
    }

    public let capacity: Int
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var clock: UInt64 = 0

    public init(capacity: Int = GeminiAdapter.defaultSignatureCapacity) {
        self.capacity = max(capacity, 1)
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    public func store(_ signature: String, for toolUseID: String, backend: GeminiBackend) {
        guard GeminiThoughtSignature.isPlausible(signature), !toolUseID.isEmpty, toolUseID.utf8.count <= 256 else {
            return
        }
        lock.lock()
        defer { lock.unlock() }
        clock += 1
        entries[toolUseID] = Entry(signature: signature, backend: backend, stamp: clock)
        guard entries.count > capacity else { return }
        // Evict down to three quarters at once so a full cache does not sort on every insert.
        let keep = max(capacity * 3 / 4, 1)
        let oldest = entries.sorted { $0.value.stamp < $1.value.stamp }.prefix(entries.count - keep)
        for (key, _) in oldest { entries[key] = nil }
    }

    /// The signature for a call, only when the same backend issued it.
    public func signature(for toolUseID: String, backend: GeminiBackend) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[toolUseID], entry.backend == backend else { return nil }
        clock += 1
        entry.stamp = clock
        entries[toolUseID] = entry
        return entry.signature
    }
}

// MARK: Google errors

/// A Google RPC error body: `{"error": {"code", "message", "status", "details": [...]}}`, read
/// the way the Gemini CLI reads it (googleErrors.ts): an array body uses its first element, a
/// message that is itself a JSON error is unwrapped, and `@type` keys may carry stray spaces.
struct GoogleRPCError: Equatable {
    struct ErrorInfo: Equatable {
        var reason: String
        var domain: String?
        var metadata: [String: String]
    }

    var code: Int?
    var message: String
    var status: String?
    var details: [JSONObject]

    init?(body: Data) {
        guard var root = try? JSONValue(data: body) else { return nil }
        if let first = root[0] { root = first }
        guard let error = root["error"] else { return nil }
        self.init(error: error)
    }

    init?(error: JSONValue) {
        var current = error
        for _ in 0..<10 {
            guard let text = current["message"]?.asString, let nested = try? JSONValue(parsing: text) else { break }
            let unwrapped = nested[0] ?? nested
            guard let inner = unwrapped["error"], inner.asObject != nil else { break }
            current = inner
        }
        guard current.asObject != nil else { return nil }
        code = current["code"]?.asInt
        message = current["message"]?.asString ?? ""
        status = current["status"]?.asString
        details = (current["details"]?.asArray ?? []).compactMap { detail in
            guard let object = detail.asObject,
                  let key = object.keys.first(where: { $0.trimmingCharacters(in: .whitespaces) == "@type" }),
                  let type = object[key]?.asString
            else { return nil }
            var normalised = object
            normalised[key] = nil
            normalised["@type"] = .string(type)
            return normalised
        }
    }

    private func detail(_ name: String) -> JSONObject? {
        details.first { $0["@type"]?.asString == "type.googleapis.com/google.rpc." + name }
    }

    var errorInfo: ErrorInfo? {
        guard let info = detail("ErrorInfo"), let reason = info["reason"]?.asString else { return nil }
        var metadata: [String: String] = [:]
        for (key, value) in info["metadata"]?.asObject ?? JSONObject() {
            if let s = value.asString { metadata[key] = s }
        }
        return ErrorInfo(reason: reason, domain: info["domain"]?.asString, metadata: metadata)
    }

    /// `RetryInfo.retryDelay` in seconds; a zero or unparseable delay counts as none.
    var retryDelay: TimeInterval? {
        guard let text = detail("RetryInfo")?["retryDelay"]?.asString,
              let seconds = GeminiErrors.parseDuration(text), seconds > 0
        else { return nil }
        return seconds
    }

    var quotaIDs: [String] {
        (detail("QuotaFailure")?["violations"]?.asArray ?? []).compactMap { $0["quotaId"]?.asString }
    }

    var helpLinks: [String] {
        (detail("Help")?["links"]?.asArray ?? []).compactMap { $0["url"]?.asString }
    }
}

/// Classification and message rules shared by the adapter and the stream transcoder.
enum GeminiErrors {
    /// Longer waits than this mean the account is effectively locked out (MAX_RETRYABLE_DELAY_SECONDS).
    static let maxRetryableDelay: TimeInterval = 300
    /// How long an account rests after Google reports no model capacity without a delay.
    static let capacityRest: TimeInterval = 600
    static let cloudCodeDomains: Set<String> = [
        "cloudcode-pa.googleapis.com", "staging-cloudcode-pa.googleapis.com", "autopush-cloudcode-pa.googleapis.com",
    ]
    /// ErrorInfo reasons that mean the key, token or project is not allowed to call the API.
    static let credentialReasons: Set<String> = [
        "API_KEY_INVALID", "API_KEY_SERVICE_BLOCKED", "API_KEY_HTTP_REFERRER_BLOCKED", "API_KEY_IP_ADDRESS_BLOCKED",
        "API_KEY_ANDROID_APP_BLOCKED", "API_KEY_IOS_APP_BLOCKED", "SERVICE_DISABLED", "CONSUMER_INVALID",
        "CONSUMER_SUSPENDED", "ACCESS_TOKEN_SCOPE_INSUFFICIENT", "IAM_PERMISSION_DENIED", "USER_PROJECT_DENIED",
        "PROJECT_DENIED", "BILLING_DISABLED",
    ]
    static let credentialPhrases = [
        "project", "api key", "caller does not have permission", "credential", "unregistered callers",
    ]

    /// "34.074824224s" or "900ms" in seconds.
    static func parseDuration(_ text: String) -> TimeInterval? {
        let value: Double?
        if text.hasSuffix("ms") {
            value = Double(text.dropLast(2)).map { $0 / 1000 }
        } else if text.hasSuffix("s") {
            value = Double(text.dropLast())
        } else {
            value = nil
        }
        guard let value, value.isFinite, value >= 0 else { return nil }
        return value
    }

    static func retryDelayInMessage(_ message: String) -> TimeInterval? {
        guard let range = message.range(of: #"Please retry in [0-9.]+(ms|s)"#, options: .regularExpression) else {
            return nil
        }
        return parseDuration(String(message[range].dropFirst("Please retry in ".count)))
    }

    static func saysLimitZero(_ lower: String) -> Bool {
        lower.range(of: #"limit:\s*0(?![0-9]|\.[0-9])"#, options: .regularExpression) != nil
    }

    static func saysSpendingCap(_ lower: String) -> Bool {
        lower.range(of: #"\b(spending|spend)\s+cap\b"#, options: .regularExpression) != nil
    }

    static func saysCapacity(_ message: String) -> Bool {
        message.range(of: #"exhausted your capacity|capacity exceeded|MODEL_CAPACITY_EXHAUSTED"#,
                      options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func isCloudCodeDomain(_ domain: String?) -> Bool {
        guard let domain else { return false }
        let cleaned = String(String.UnicodeScalarView(domain.unicodeScalars.filter {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-")
        }))
        return cloudCodeDomains.contains(cleaned)
    }

    static func isValidationRequired(_ error: GoogleRPCError?) -> Bool {
        guard let info = error?.errorInfo else { return false }
        return info.reason == "VALIDATION_REQUIRED" && isCloudCodeDomain(info.domain)
    }

    /// A 403 the user has to fix on the account (validation, revoked key, disabled API, wrong
    /// project), as opposed to a refusal of this one request.
    static func isCredentialProblem(_ error: GoogleRPCError?) -> Bool {
        guard let error else { return false }
        if isValidationRequired(error) { return true }
        if let reason = error.errorInfo?.reason, credentialReasons.contains(reason) { return true }
        guard error.status == "PERMISSION_DENIED" else { return false }
        let lower = error.message.lowercased()
        return credentialPhrases.contains { lower.contains($0) }
    }

    /// Daily quotas of the public API reset at midnight Pacific time.
    static func nextPacificMidnight(after now: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? TimeZone(secondsFromGMT: -8 * 3600)!
        let today = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: 1, to: today) ?? now + 86400
    }

    static func isPromptTooLong(_ message: String) -> Bool {
        let lower = message.lowercased()
        return (lower.contains("input token count") && lower.contains("exceeds"))
            || lower.contains("exceeds the maximum number of tokens")
            || lower.contains("context length") || lower.contains("context window")
            || lower.contains("prompt is too long") || lower.contains("too many tokens")
    }

    /// Removes anything shaped like a Google credential or a project name from upstream text
    /// before it is shown to the user.
    static func redact(_ text: String) -> String {
        var out = text
        let patterns: [(String, String)] = [
            (#"ya29\.[A-Za-z0-9._~+/=-]+"#, "[redacted]"),
            (#"AIza[0-9A-Za-z_-]{20,}"#, "[redacted]"),
            (#"(?i)bearer\s+[A-Za-z0-9._~+/=-]+"#, "Bearer [redacted]"),
            (#"(?i)\b(projects?)([/ ]+)['"]?[a-z0-9][a-z0-9.:-]*[0-9-][a-z0-9.:-]*"#, "$1$2[redacted]"),
        ]
        for (pattern, template) in patterns {
            out = out.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        return out
    }

    struct Mapped: Equatable {
        var type: String
        var message: String
        var retryAfter: Int?
    }

    /// The Anthropic error Claude Code should see for a Google error. Claude Code compacts the
    /// conversation only when a 400 message starts with "prompt is too long".
    static func anthropicError(status: Int, error: GoogleRPCError?) -> Mapped {
        // Cut before the validation link is appended so the link survives the writer's limit.
        let upstream = String(redact(error?.message.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").prefix(800))
        let detail = upstream.isEmpty ? "Gemini returned HTTP \(status)." : "Gemini: " + upstream
        if [400, 413].contains(status) && isPromptTooLong(upstream) {
            return Mapped(type: "invalid_request_error", message: "prompt is too long: " + upstream)
        }
        let reason = error?.errorInfo?.reason ?? ""
        let delay = error?.retryDelay ?? retryDelayInMessage(upstream)
        let retryAfter = delay.map { Int(min($0.rounded(.up), 86400 * 7)) }
        switch status {
        case 400:
            if reason == "API_KEY_INVALID" { return Mapped(type: "authentication_error", message: detail) }
            return Mapped(type: "invalid_request_error", message: detail)
        case 401:
            return Mapped(type: "authentication_error", message: detail)
        case 403:
            guard isValidationRequired(error) else { return Mapped(type: "permission_error", message: detail) }
            var message = detail + " Google asks you to verify this account"
            if let link = validationLink(error) { message += ": " + link } else { message += "." }
            return Mapped(type: "permission_error", message: message)
        case 404:
            return Mapped(type: "not_found_error", message: detail)
        case 413:
            return Mapped(type: "request_too_large", message: detail)
        case 429:
            let overloaded = upstream.lowercased().contains("overloaded")
            if reason.hasPrefix("MODEL_CAPACITY") || saysCapacity(upstream) || overloaded {
                return Mapped(type: "overloaded_error", message: detail, retryAfter: retryAfter)
            }
            return Mapped(type: "rate_limit_error", message: detail, retryAfter: retryAfter)
        case 499, 503:
            return Mapped(type: "overloaded_error", message: detail, retryAfter: retryAfter)
        case 500...599:
            if upstream.lowercased().contains("overloaded") { return Mapped(type: "overloaded_error", message: detail) }
            return Mapped(type: "api_error", message: detail)
        case 402...499:
            return Mapped(type: "invalid_request_error", message: detail)
        default:
            return Mapped(type: "api_error", message: detail)
        }
    }

    /// The verification page from `Help.links[0]` or `ErrorInfo.metadata`, only when it is a
    /// plain https URL.
    static func validationLink(_ error: GoogleRPCError?) -> String? {
        let candidates = [error?.helpLinks.first, error?.errorInfo?.metadata["validation_link"],
                          error?.errorInfo?.metadata["validation_url"]]
        return candidates.compactMap { $0 }.first { link in
            link.hasPrefix("https://") && link.utf8.count <= 2048
                && link.unicodeScalars.allSatisfy { $0.isASCII && $0.value > 0x20 && $0.value < 0x7F }
        }
    }
}

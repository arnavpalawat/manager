import XCTest
@testable import ManagerKit

final class GeminiAdapterTests: XCTestCase {
    /// 2026-12-22 20:00 UTC, which is noon Pacific.
    private let now = ISO8601DateFormatter().date(from: "2026-12-22T20:00:00Z")!
    private let midnightPacific = ISO8601DateFormatter().date(from: "2026-12-23T08:00:00Z")!
    private let apiKey = Credential.geminiKey("AIzaSyTestKey0123456789")
    private let login = Credential.geminiOAuth(accessToken: "ya29.testtoken", projectID: "my-proj-123")
    private let hello: JSONValue = ["role": "user", "content": "hello"]
    private let sentinel = JSONValue.string(GeminiThoughtSignature.skipValidator)

    // MARK: Helpers

    private func target(_ credential: Credential, model: TargetModel = .named("gemini-2.5-pro"),
                        small: String? = nil) -> ResolvedTarget {
        ResolvedTarget(account: Account(vendor: .gemini, kind: .apiKey, label: "Gemini"), credential: credential,
                       model: model, smallModel: small)
    }

    private func inbound(_ body: JSONValue, method: String = "POST", path: String = "/v1/messages") -> GatewayRequest {
        GatewayRequest(pane: UUID(), method: method, path: path, query: "beta=true", body: body.serialized())
    }

    private func messages(_ messages: [JSONValue], model: String = "claude-sonnet-4-5", stream: Bool = true,
                          extra: JSONObject = [:]) -> JSONValue {
        var o: JSONObject = ["model": .string(model), "max_tokens": 4096, "stream": .bool(stream),
                             "messages": .array(messages)]
        for (key, value) in extra { o[key] = value }
        return .object(o)
    }

    /// The upstream request for a plain "hello" (or `body`) sent to `target`.
    private func send(_ target: ResolvedTarget, _ body: JSONValue? = nil, method: String = "POST",
                      path: String = "/v1/messages",
                      adapter: GeminiAdapter = GeminiAdapter()) throws -> OutboundRequest {
        try adapter.upstreamRequest(inbound(body ?? messages([hello]), method: method, path: path), target: target)
    }

    private func decode(_ data: Data, file: StaticString = #filePath, line: UInt = #line) -> JSONValue {
        do { return try JSONValue(data: data) } catch {
            XCTFail("not JSON: \(error)", file: file, line: line)
            return nil
        }
    }

    private func assertUnsupported(_ expression: @autoclosure () throws -> OutboundRequest,
                                   mustNotContain secret: String? = nil,
                                   file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try expression(), file: file, line: line) { error in
            guard case AdapterError.unsupported(let message) = error else {
                return XCTFail("expected unsupported, got \(error)", file: file, line: line)
            }
            if let secret {
                XCTAssertFalse(message.contains(secret), "error message leaks the secret", file: file, line: line)
            }
        }
    }

    // MARK: Google error fixtures

    private func google(_ code: Int, _ status: String, _ message: String, _ details: [JSONValue] = []) -> Data {
        JSONValue.object(["error": ["code": .int(Int64(code)), "message": .string(message), "status": .string(status),
                                    "details": .array(details)]]).serialized()
    }

    private func exhausted(_ message: String, _ details: [JSONValue] = []) -> Data {
        google(429, "RESOURCE_EXHAUSTED", message, details)
    }

    private func errorInfo(_ reason: String, domain: String = "cloudcode-pa.googleapis.com",
                           metadata: JSONObject = [:]) -> JSONValue {
        ["@type": "type.googleapis.com/google.rpc.ErrorInfo", "reason": .string(reason), "domain": .string(domain),
         "metadata": .object(metadata)]
    }

    private func retryInfo(_ delay: String) -> JSONValue {
        ["@type": "type.googleapis.com/google.rpc.RetryInfo", "retryDelay": .string(delay)]
    }

    private func quotaFailure(_ id: String) -> JSONValue {
        ["@type": "type.googleapis.com/google.rpc.QuotaFailure", "violations": [[
            "quotaMetric": "generativelanguage.googleapis.com/generate_content_free_tier_requests",
            "quotaId": .string(id), "quotaDimensions": ["location": "global", "model": "gemini-2.5-pro"],
            "quotaValue": "50",
        ]]]
    }

    private func help(_ url: String) -> JSONValue {
        ["@type": "type.googleapis.com/google.rpc.Help", "links": [["description": "Verify", "url": .string(url)]]]
    }

    private func outcome(_ status: Int, _ body: Data) -> UpstreamOutcome {
        GeminiAdapter().outcome(status: status, headers: HTTPHeaders(), errorBody: body, now: now)
    }

    // MARK: Upstream request

    func testAPIKeyRequestGoesToTheGeminiAPIWithTheBareRequestObject() throws {
        let out = try send(target(apiKey))
        XCTAssertEqual(out.method, "POST")
        XCTAssertEqual(out.url.absoluteString, "https://generativelanguage.googleapis.com/v1beta/models/"
                       + "gemini-2.5-pro:streamGenerateContent?alt=sse")
        XCTAssertEqual(out.headers["x-goog-api-key"], "AIzaSyTestKey0123456789")
        XCTAssertEqual(out.headers["content-type"], "application/json")
        XCTAssertNil(out.headers["authorization"])
        let body = decode(out.body)
        XCTAssertEqual(body["contents"], [["role": "user", "parts": [["text": "hello"]]]])
        XCTAssertNotNil(body["generationConfig"])
        XCTAssertNil(body["request"])
        XCTAssertNil(body["session_id"])
        XCTAssertNil(body["model"])
    }

    func testCodeAssistRequestUsesTheEnvelopeBearerTokenAndUserAgent() throws {
        let raw = messages([hello], extra: ["metadata": ["user_id": #"{"session_id":"sess-1"}"#]])
        let out = try send(target(login), raw)
        XCTAssertEqual(out.url.absoluteString,
                       "https://cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse")
        XCTAssertEqual(out.headers["authorization"], "Bearer ya29.testtoken")
        XCTAssertEqual(out.headers["user-agent"],
                       "GeminiCLI/\(GeminiAdapter.cliVersion)/gemini-2.5-pro (darwin; arm64)")
        XCTAssertEqual(out.headers["content-type"], "application/json")
        XCTAssertNil(out.headers["x-goog-api-key"])
        let body = decode(out.body)
        XCTAssertEqual(body["model"], "gemini-2.5-pro")
        XCTAssertEqual(body["project"], "my-proj-123")
        XCTAssertEqual(body["user_prompt_id"]?.asString?.isEmpty, false)
        XCTAssertEqual(body["request"]?["contents"], [["role": "user", "parts": [["text": "hello"]]]])
        let key = try AnthropicRequest.parse(raw.serialized()).conversationKey
        XCTAssertEqual(body["request"]?["session_id"], .string(key))
        XCTAssertNotNil(body["request"]?["generationConfig"])
    }

    func testSessionIDStaysTheSameAsTheConversationGrows() throws {
        let first = try send(target(login))
        let longer = messages([hello, ["role": "assistant", "content": "hi"], ["role": "user", "content": "more"]])
        let later = try send(target(login), longer)
        XCTAssertEqual(decode(first.body)["request"]?["session_id"], decode(later.body)["request"]?["session_id"])
    }

    func testOnlyPostMessagesIsServed() {
        assertUnsupported(try send(target(apiKey), method: "GET"))
        assertUnsupported(try send(target(apiKey), path: "/v1/messages/count_tokens"))
        assertUnsupported(try send(target(apiKey), path: "/v1/models"))
    }

    func testAsRequestedAndInvalidModelsAreRejected() {
        assertUnsupported(try send(target(apiKey, model: .asRequested)))
        for bad in ["gemini/../x", "gemini:pro", "", "gemini pro"] {
            assertUnsupported(try send(target(apiKey, model: .named(bad))))
        }
        assertUnsupported(try send(target(apiKey, small: "bad/model"), messages([hello], model: "claude-haiku-4-5")))
    }

    func testSmallModelServesHaikuRequestsOnly() throws {
        let haikuRequest = messages([hello], model: "claude-haiku-4-5")
        let haiku = try send(target(apiKey, small: "gemini-2.5-flash"), haikuRequest)
        XCTAssertTrue(haiku.url.absoluteString.contains("/models/gemini-2.5-flash:"))
        let sonnet = try send(target(apiKey, small: "gemini-2.5-flash"))
        XCTAssertTrue(sonnet.url.absoluteString.contains("/models/gemini-2.5-pro:"))
        let noSmall = try send(target(apiKey), haikuRequest)
        XCTAssertTrue(noSmall.url.absoluteString.contains("/models/gemini-2.5-pro:"))
        let codeAssist = try send(target(login, small: "gemini-2.5-flash"), haikuRequest)
        XCTAssertEqual(decode(codeAssist.body)["model"], "gemini-2.5-flash")
        XCTAssertTrue(codeAssist.headers["user-agent"]?.contains("/gemini-2.5-flash ") == true)
    }

    func testOtherVendorsCredentialsAreRejected() {
        for credential in [Credential.claudeKey("sk-ant-x"), .claudeOAuth(token: "t"), .openAIKey("sk-x"),
                           .chatGPT(accessToken: "a", accountID: "b"), .clientOwn] {
            assertUnsupported(try send(target(credential)))
        }
    }

    func testHeaderUnsafeSecretsAndProjectsAreRejectedWithoutEchoingThem() {
        assertUnsupported(try send(target(.geminiKey("AIzaLeak\r\nX-Evil: 1"))), mustNotContain: "AIzaLeak")
        assertUnsupported(try send(target(.geminiKey(""))))
        assertUnsupported(try send(target(.geminiOAuth(accessToken: "ya29 leak", projectID: "p1"))),
                          mustNotContain: "ya29")
        assertUnsupported(try send(target(.geminiOAuth(accessToken: "ya29.ok", projectID: ""))))
        assertUnsupported(try send(target(.geminiOAuth(accessToken: "ya29.ok", projectID: "p\",\"x\":\"y"))))
    }

    func testMalformedOrEmptyRequestsAreRejected() {
        let garbage = GatewayRequest(pane: UUID(), method: "POST", path: "/v1/messages", body: Data("not json".utf8))
        XCTAssertThrowsError(try GeminiAdapter().upstreamRequest(garbage, target: target(apiKey))) {
            XCTAssertEqual($0 as? AdapterError, .malformedRequest("body is not valid JSON"))
        }
        XCTAssertThrowsError(try send(target(apiKey), messages([]))) {
            XCTAssertEqual($0 as? AdapterError, .malformedRequest("messages is empty"))
        }
    }

    func testSchemaSanitisingIsOptIn() throws {
        let schema: JSONValue = ["$schema": "x", "type": "object", "properties": [:], "additionalProperties": false]
        let raw = messages([hello], extra: ["tools": [["name": "T", "input_schema": schema]]])
        let plain = decode(try send(target(apiKey), raw).body)
        XCTAssertEqual(plain["tools"]?[0]?["functionDeclarations"]?[0]?["parametersJsonSchema"], schema)
        let cleaned = decode(try send(target(apiKey), raw, adapter: GeminiAdapter(sanitizeSchemas: true)).body)
        XCTAssertEqual(cleaned["tools"]?[0]?["functionDeclarations"]?[0]?["parametersJsonSchema"],
                       ["type": "object", "properties": [:]])
    }

    // MARK: Signature round trip

    private func learnSignature(_ adapter: GeminiAdapter, credential: Credential) {
        let request = inbound(messages([["role": "user", "content": "list"]]))
        var transcoder = adapter.transcoder(for: request, target: target(credential))!
        let call: JSONValue = ["functionCall": ["name": "Bash", "args": ["command": "ls"], "id": "call_7"],
                               "thoughtSignature": "UkVBTA=="]
        let chunk: JSONValue = ["candidates": [["content": ["role": "model", "parts": [call]], "finishReason": "STOP"]]]
        _ = transcoder.feed(Data(("data: " + chunk.serializedString() + "\n\n").utf8))
        _ = transcoder.finish()
    }

    private func followUp() -> JSONValue {
        messages([
            ["role": "user", "content": "list"],
            ["role": "assistant", "content": [["type": "tool_use", "id": "call_7", "name": "Bash",
                                               "input": ["command": "ls"]]]],
            ["role": "user", "content": [["type": "tool_result", "tool_use_id": "call_7", "content": "a.txt"]]],
        ])
    }

    func testSignatureLearnedFromAReplyIsSentBackOnTheNextRequest() throws {
        let adapter = GeminiAdapter()
        learnSignature(adapter, credential: apiKey)
        let body = decode(try send(target(apiKey), followUp(), adapter: adapter).body)
        XCTAssertEqual(body["contents"]?[1]?["parts"]?[0]?["thoughtSignature"], "UkVBTA==")
    }

    func testSignatureIsNeverReusedOnTheOtherBackend() throws {
        let adapter = GeminiAdapter()
        learnSignature(adapter, credential: apiKey)
        let out = try send(target(login), followUp(), adapter: adapter)
        XCTAssertEqual(decode(out.body)["request"]?["contents"]?[1]?["parts"]?[0]?["thoughtSignature"], sentinel)
        XCTAssertFalse(String(decoding: out.body, as: UTF8.self).contains("UkVBTA=="))
    }

    func testSeparateAdaptersDoNotShareSignatures() throws {
        learnSignature(GeminiAdapter(), credential: apiKey)
        let body = decode(try send(target(apiKey), followUp()).body)
        XCTAssertEqual(body["contents"]?[1]?["parts"]?[0]?["thoughtSignature"], sentinel)
    }

    func testTranscoderFollowsTheRequestedStreamingMode() {
        let adapter = GeminiAdapter()
        let streaming = adapter.transcoder(for: inbound(messages([hello], stream: true)), target: target(apiKey))
        XCTAssertEqual(streaming?.responseHeaders["content-type"], "text/event-stream")
        let single = adapter.transcoder(for: inbound(messages([hello], stream: false)), target: target(apiKey))
        XCTAssertEqual(single?.responseHeaders["content-type"], "application/json")
        XCTAssertEqual(single?.responseHeaders["cache-control"], "no-cache")
    }

    func testUsageIsNotReadFromHeaders() {
        let headers = HTTPHeaders([("x-ratelimit-remaining", "5")])
        XCTAssertNil(GeminiAdapter().usage(headers: headers, now: now))
    }

    // MARK: Signature cache

    func testSignatureCacheEvictsLeastRecentlyUsedEntries() {
        let cache = GeminiSignatureCache(capacity: 8)
        for n in 0..<8 { cache.store("U0lH\(n)", for: "id\(n)", backend: .apiKey) }
        XCTAssertEqual(cache.signature(for: "id0", backend: .apiKey), "U0lH0")
        cache.store("U0lH8", for: "id8", backend: .apiKey)
        XCTAssertLessThanOrEqual(cache.count, 8)
        XCTAssertEqual(cache.signature(for: "id0", backend: .apiKey), "U0lH0")
        XCTAssertNil(cache.signature(for: "id1", backend: .apiKey))
        XCTAssertEqual(cache.signature(for: "id8", backend: .apiKey), "U0lH8")
    }

    func testSignatureCacheRejectsImplausibleValues() {
        let cache = GeminiSignatureCache()
        cache.store("has spaces", for: "a", backend: .apiKey)
        cache.store("", for: "b", backend: .apiKey)
        cache.store("U0lH", for: "", backend: .apiKey)
        XCTAssertEqual(cache.count, 0)
    }

    func testSignatureCacheStaysBoundedUnderConcurrentUse() {
        let cache = GeminiSignatureCache(capacity: 64)
        DispatchQueue.concurrentPerform(iterations: 2000) { n in
            cache.store("U0lH", for: "id\(n)", backend: n % 2 == 0 ? .apiKey : .codeAssist)
            _ = cache.signature(for: "id\(n / 2)", backend: .apiKey)
        }
        XCTAssertLessThanOrEqual(cache.count, 64)
        XCTAssertGreaterThan(cache.count, 0)
    }

    // MARK: Outcome

    func testSuccessAndAuthenticationStatuses() {
        XCTAssertEqual(outcome(200, Data()), .success)
        let invalid = google(401, "UNAUTHENTICATED", "Request had invalid authentication credentials.")
        XCTAssertEqual(outcome(401, invalid), .unauthorized)
        XCTAssertEqual(outcome(404, google(404, "NOT_FOUND", "models/gemini-9 is not found")), .other)
    }

    func testForbiddenIsUnauthorizedOnlyWhenTheAccountItselfIsRefused() {
        let validation = google(403, "PERMISSION_DENIED", "Verify your account to continue.",
                                [errorInfo("VALIDATION_REQUIRED"), help("https://accounts.google.com/continue?x=1")])
        XCTAssertEqual(outcome(403, validation), .unauthorized)
        let project = google(403, "PERMISSION_DENIED", "Permission denied on resource project my-proj-123.")
        XCTAssertEqual(outcome(403, project), .unauthorized)
        let disabled = google(403, "PERMISSION_DENIED", "Generative Language API has not been used.",
                              [errorInfo("SERVICE_DISABLED", domain: "googleapis.com")])
        XCTAssertEqual(outcome(403, disabled), .unauthorized)
        let foreignValidation = google(403, "FAILED_PRECONDITION", "Verify elsewhere.",
                                       [errorInfo("VALIDATION_REQUIRED", domain: "example.com")])
        XCTAssertEqual(outcome(403, foreignValidation), .other)
        XCTAssertEqual(outcome(403, google(403, "PERMISSION_DENIED", "This content is not allowed.")), .other)
        XCTAssertEqual(outcome(403, Data("<html>Forbidden</html>".utf8)), .other)
    }

    func testBadRequestsAreOtherUnlessTheKeyIsInvalidOrTheCapIsReached() {
        XCTAssertEqual(outcome(400, google(400, "INVALID_ARGUMENT", "Invalid JSON payload received.")), .other)
        let badKey = google(400, "INVALID_ARGUMENT", "API key not valid. Please pass a valid API key.",
                            [errorInfo("API_KEY_INVALID", domain: "googleapis.com")])
        XCTAssertEqual(outcome(400, badKey), .unauthorized)
        let cap = google(400, "FAILED_PRECONDITION", "Your project has exceeded its spending cap.")
        XCTAssertEqual(outcome(400, cap), .limited(until: nil))
    }

    func testHardZeroLimitAndSpendingCapRestTheAccountIndefinitely() {
        let zero = exhausted("Quota exceeded for metric: generate_content_free_tier_requests, limit: 0, "
                             + "model: gemini-2.5-pro", [retryInfo("20s")])
        XCTAssertEqual(outcome(429, zero), .limited(until: nil))
        XCTAssertEqual(outcome(429, exhausted("Project spend cap reached.")), .limited(until: nil))
        XCTAssertEqual(outcome(429, exhausted("Quota exceeded, limit: 50", [retryInfo("20s")])), .transient)
    }

    func testCodeAssistQuotaReasons() {
        let quota = errorInfo("QUOTA_EXHAUSTED")
        let rate = errorInfo("RATE_LIMIT_EXCEEDED")
        XCTAssertEqual(outcome(429, exhausted("Quota.", [quota, retryInfo("3600s")])), .limited(until: now + 3600))
        XCTAssertEqual(outcome(429, exhausted("Quota.", [quota])), .limited(until: nil))
        XCTAssertEqual(outcome(429, exhausted("Slow down.", [rate, retryInfo("34.07s")])), .transient)
        XCTAssertEqual(outcome(429, exhausted("Slow down.", [rate, retryInfo("900ms")])), .transient)
        XCTAssertEqual(outcome(429, exhausted("Slow down.", [rate, retryInfo("600s")])), .limited(until: now + 600))
        XCTAssertEqual(outcome(429, exhausted("Slow down.", [rate])), .limited(until: nil))
        let stray = errorInfo("QUOTA_EXHAUSTED", domain: "cloudcode-pa.googleapis.com\"")
        XCTAssertEqual(outcome(429, exhausted("Quota.", [stray, retryInfo("60s")])), .limited(until: now + 60))
    }

    func testCapacityAndCreditReasons() {
        let noCapacity = exhausted("No capacity available for model gemini-2.5-pro.",
                                   [errorInfo("MODEL_CAPACITY_EXHAUSTED")])
        XCTAssertEqual(outcome(429, noCapacity), .limited(until: now + 600))
        let exceeded = google(503, "UNAVAILABLE", "No capacity.",
                              [errorInfo("MODEL_CAPACITY_EXCEEDED"), retryInfo("30s")])
        XCTAssertEqual(outcome(503, exceeded), .limited(until: now + 30))
        let credits = exhausted("Insufficient credits.",
                                [errorInfo("INSUFFICIENT_G1_CREDITS_BALANCE", domain: "googleapis.com")])
        XCTAssertEqual(outcome(429, credits), .limited(until: nil))
        let message = google(503, "UNAVAILABLE", "You have exhausted your capacity on this model.")
        XCTAssertEqual(outcome(503, message), .limited(until: now + 600))
    }

    func testPublicAPIQuotaWindows() {
        let daily = exhausted("You exceeded your current quota.",
                              [quotaFailure("GenerateRequestsPerDayPerProjectPerModel-FreeTier"), retryInfo("20s")])
        XCTAssertEqual(outcome(429, daily), .limited(until: midnightPacific))
        let perMinute = exhausted("You exceeded your current quota.",
                                  [quotaFailure("GenerateRequestsPerMinutePerProjectPerModel-FreeTier")])
        XCTAssertEqual(outcome(429, perMinute), .transient)
        let perMinuteDelay = exhausted("Quota.", [quotaFailure("GenerateRequestsPerMinutePerProjectPerModel"),
                                                  retryInfo("20s")])
        XCTAssertEqual(outcome(429, perMinuteDelay), .transient)
        XCTAssertEqual(outcome(429, exhausted("Quota.", [retryInfo("3600s")])), .limited(until: now + 3600))
        let metadata = exhausted("Quota.", [errorInfo("RATE_LIMIT_EXCEEDED", domain: "googleapis.com",
                                                      metadata: ["quota_limit": "GenerateContentRequestsPerMinute"])])
        XCTAssertEqual(outcome(429, metadata), .transient)
    }

    func testDailyQuotaResetIsTheNextPacificMidnightAcrossDaylightSaving() {
        let summer = ISO8601DateFormatter().date(from: "2026-07-01T06:30:00Z")!  // 23:30 PDT on June 30
        XCTAssertEqual(GeminiErrors.nextPacificMidnight(after: summer),
                       ISO8601DateFormatter().date(from: "2026-07-01T07:00:00Z")!)
    }

    func testRetryHintsInTheMessageWithoutDetails() {
        XCTAssertEqual(outcome(429, exhausted("Too many requests. Please retry in 12.5s.")), .transient)
        XCTAssertEqual(outcome(429, exhausted("Quota. Please retry in 400s.")), .limited(until: now + 400))
        XCTAssertEqual(outcome(429, Data()), .transient)
        XCTAssertEqual(outcome(429, Data("rate limited".utf8)), .transient)
        XCTAssertEqual(outcome(499, google(499, "CANCELLED", "The operation was cancelled.")), .transient)
    }

    func testServerErrorsAreTransient() {
        XCTAssertEqual(outcome(500, google(500, "INTERNAL", "An internal error has occurred.")), .transient)
        XCTAssertEqual(outcome(502, Data("<html>Bad Gateway</html>".utf8)), .transient)
        let overloaded = google(503, "UNAVAILABLE", "The model is overloaded. Please try again later.")
        XCTAssertEqual(outcome(503, overloaded), .transient)
        XCTAssertEqual(outcome(504, Data()), .transient)
    }

    func testWrappedAndNestedErrorBodiesAreUnderstood() {
        let inner: JSONValue = ["error": ["code": 429, "message": "Daily quota.", "status": "RESOURCE_EXHAUSTED",
                                          "details": [quotaFailure("GenerateRequestsPerDayPerProject")]]]
        let outer: JSONValue = [["error": ["code": 429, "message": .string(inner.serializedString())]]]
        XCTAssertEqual(outcome(429, outer.serialized()), .limited(until: midnightPacific))
        let spacedType: JSONValue = ["error": ["code": 429, "message": "Quota.", "details": [
            ["@type ": "type.googleapis.com/google.rpc.ErrorInfo", "reason": "QUOTA_EXHAUSTED",
             "domain": "cloudcode-pa.googleapis.com"],
        ]]]
        XCTAssertEqual(outcome(429, spacedType.serialized()), .limited(until: nil))
    }

    // MARK: Error reply

    private struct Reply {
        var status: Int
        var type: String?
        var message: String
        var retryAfter: String?
    }

    private func reply(_ status: Int, _ body: Data) -> Reply {
        let r = GeminiAdapter().errorReply(status: status, headers: HTTPHeaders(), body: body)!
        XCTAssertEqual(r.headers["content-type"], "application/json")
        let json = decode(r.body)
        XCTAssertEqual(json["type"], "error")
        return Reply(status: r.status, type: json["error"]?["type"]?.asString,
                     message: json["error"]?["message"]?.asString ?? "", retryAfter: r.headers["retry-after"])
    }

    func testContextOverflowBecomesPromptIsTooLong() {
        let r = reply(400, google(400, "INVALID_ARGUMENT", "The input token count (1200000) exceeds the maximum "
                                  + "number of tokens allowed (1048576)."))
        XCTAssertEqual(r.status, 400)
        XCTAssertEqual(r.type, "invalid_request_error")
        XCTAssertTrue(r.message.hasPrefix("prompt is too long"), r.message)
    }

    func testStatusesMapToAnthropicErrorTypes() {
        let badKey = google(400, "INVALID_ARGUMENT", "API key not valid.",
                            [errorInfo("API_KEY_INVALID", domain: "googleapis.com")])
        let cases: [(Int, Data, Int, String)] = [
            (400, google(400, "INVALID_ARGUMENT", "Invalid value at 'contents'."), 400, "invalid_request_error"),
            (400, badKey, 401, "authentication_error"),
            (401, google(401, "UNAUTHENTICATED", "Invalid credentials."), 401, "authentication_error"),
            (403, google(403, "PERMISSION_DENIED", "Denied."), 403, "permission_error"),
            (404, google(404, "NOT_FOUND", "Model not found."), 404, "not_found_error"),
            (413, google(413, "INVALID_ARGUMENT", "Request payload size exceeds the limit."), 413, "request_too_large"),
            (429, exhausted("Quota."), 429, "rate_limit_error"),
            (429, exhausted("No capacity.", [errorInfo("MODEL_CAPACITY_EXHAUSTED")]), 529, "overloaded_error"),
            (499, google(499, "CANCELLED", "Cancelled."), 529, "overloaded_error"),
            (503, google(503, "UNAVAILABLE", "The model is overloaded."), 529, "overloaded_error"),
            (500, google(500, "INTERNAL", "Internal error."), 500, "api_error"),
            (422, Data(), 400, "invalid_request_error"),
        ]
        for (status, body, expectedStatus, expectedType) in cases {
            let r = reply(status, body)
            XCTAssertEqual(r.status, expectedStatus, "\(status) \(String(decoding: body, as: UTF8.self))")
            XCTAssertEqual(r.type, expectedType, "\(status)")
        }
    }

    func testRateLimitCarriesRetryAfterInWholeSeconds() {
        XCTAssertEqual(reply(429, exhausted("Quota.", [retryInfo("34.07s")])).retryAfter, "35")
        XCTAssertEqual(reply(429, exhausted("Quota. Please retry in 1.2s.")).retryAfter, "2")
        XCTAssertEqual(reply(429, exhausted("Quota.", [retryInfo("900ms")])).retryAfter, "1")
        XCTAssertNil(reply(429, exhausted("Quota.")).retryAfter)
        XCTAssertNil(reply(400, google(400, "INVALID_ARGUMENT", "Bad.")).retryAfter)
    }

    func testValidationRequiredIncludesTheVerificationLink() {
        let withHelp = google(403, "PERMISSION_DENIED", "Verify your account.",
                              [errorInfo("VALIDATION_REQUIRED"), help("https://accounts.google.com/verify?c=1")])
        XCTAssertTrue(reply(403, withHelp).message.contains("https://accounts.google.com/verify?c=1"))
        let link: JSONObject = ["validation_link": "https://accounts.google.com/v2"]
        let withMetadata = google(403, "PERMISSION_DENIED", "Verify.",
                                  [errorInfo("VALIDATION_REQUIRED", metadata: link)])
        XCTAssertTrue(reply(403, withMetadata).message.contains("https://accounts.google.com/v2"))
        let hostile = google(403, "PERMISSION_DENIED", "Verify.",
                             [errorInfo("VALIDATION_REQUIRED"), help("javascript:alert(1)")])
        XCTAssertFalse(reply(403, hostile).message.contains("javascript:"))
    }

    func testUnreadableBodiesGiveAGenericMessage() {
        let r = reply(502, Data("<html><body>Bad Gateway</body></html>".utf8))
        XCTAssertEqual(r.status, 500)
        XCTAssertEqual(r.message, "Gemini returned HTTP 502.")
    }

    func testCredentialsAndProjectNamesAreRedactedFromMessages() {
        let leaks = ["AIzaSyA1234567890abcdefghijklmnop", "ya29.a0secret", "my-proj-123",
                     "gen-lang-client-0123456789", "abc.def"]
        let text = "Key \(leaks[0]) and token \(leaks[1]) denied on projects/\(leaks[2]) "
            + "and project \(leaks[3]); Bearer \(leaks[4])"
        let message = reply(403, google(403, "PERMISSION_DENIED", text)).message
        for leaked in leaks {
            XCTAssertFalse(message.contains(leaked), "\(leaked) in \(message)")
        }
        XCTAssertTrue(message.contains("denied"))
    }

    func testVeryLongMessagesAreCut() {
        let r = reply(400, google(400, "INVALID_ARGUMENT", String(repeating: "x", count: 5000)))
        XCTAssertLessThanOrEqual(r.message.count, AnthropicStreamWriter.maxErrorMessageLength)
    }
}

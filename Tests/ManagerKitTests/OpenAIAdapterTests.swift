import XCTest
@testable import ManagerKit

final class OpenAIAdapterTests: XCTestCase {
    private let adapter = OpenAIAdapter()
    private let now = Date(timeIntervalSince1970: 1_797_980_000)
    private let account = Account(vendor: .openai, kind: .subscription, label: "Work")
    private let chatGPT = Credential.chatGPT(accessToken: "tok-ABC.def", accountID: "acc-123")

    // MARK: Helpers

    private func target(_ credential: Credential? = nil, model: TargetModel = .named("gpt-5.6-luna"),
                        small: String? = nil) -> ResolvedTarget {
        ResolvedTarget(account: account, credential: credential ?? chatGPT, model: model, smallModel: small)
    }

    private func inbound(_ json: String = #"{"model":"claude-opus-4-5","max_tokens":100,"messages":[{"role":"user","content":"hi"}]}"#,
                         method: String = "POST", path: String = "/v1/messages") -> GatewayRequest {
        GatewayRequest(pane: UUID(), method: method, path: path,
                       headers: HTTPHeaders([("x-api-key", "client-key"), ("anthropic-version", "2023-06-01")]),
                       body: Data(json.utf8))
    }

    private func outbound(_ request: GatewayRequest? = nil, _ t: ResolvedTarget? = nil,
                          file: StaticString = #filePath, line: UInt = #line) -> (OutboundRequest, JSONValue)? {
        do {
            let out = try adapter.upstreamRequest(request ?? inbound(), target: t ?? target())
            return (out, try JSONValue(data: out.body))
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
            return nil
        }
    }

    private func data(_ s: String) -> Data { Data(s.utf8) }

    private func decodeError(_ reply: GatewayReply?) -> (status: Int, type: String?, message: String) {
        let body = reply.flatMap { try? JSONValue(data: $0.body) }
        return (reply?.status ?? 0, body?["error"]?["type"]?.asString, body?["error"]?["message"]?.asString ?? "")
    }

    // MARK: Request

    func testChatGPTRequestGoesToTheCodexBackendWithItsHeaders() {
        guard let (out, body) = outbound() else { return }
        XCTAssertEqual(out.method, "POST")
        XCTAssertEqual(out.url.absoluteString, "https://chatgpt.com/backend-api/codex/responses")
        XCTAssertEqual(out.headers["authorization"], "Bearer tok-ABC.def")
        XCTAssertEqual(out.headers["chatgpt-account-id"], "acc-123")
        XCTAssertEqual(out.headers["content-type"], "application/json")
        XCTAssertEqual(out.headers["accept"], "text/event-stream")
        XCTAssertEqual(out.headers["user-agent"], "Manager-Gateway")
        XCTAssertNotNil(out.headers["session-id"].flatMap(UUID.init(uuidString:)))
        XCTAssertNil(out.headers["x-openai-internal-codex-responses-lite"])
        XCTAssertNil(out.headers["x-api-key"], "the client's own credential is never forwarded")
        XCTAssertNil(out.headers["anthropic-version"])
        XCTAssertEqual(body["model"], "gpt-5.6-luna")
        XCTAssertEqual(body["stream"], true)
        XCTAssertEqual(body["store"], false)
    }

    func testAPIKeyRequestGoesToTheResponsesAPI() {
        guard let (out, body) = outbound(nil, target(.openAIKey("sk-test-123"))) else { return }
        XCTAssertEqual(out.url.absoluteString, "https://api.openai.com/v1/responses")
        XCTAssertEqual(out.headers["authorization"], "Bearer sk-test-123")
        XCTAssertNil(out.headers["chatgpt-account-id"])
        XCTAssertNil(out.headers["session-id"])
        XCTAssertNil(out.headers["x-openai-internal-codex-responses-lite"])
        XCTAssertEqual(body["stream"], true)
        XCTAssertEqual(body["store"], false)
    }

    func testTemperatureAndTopPAreNeverSent() {
        let json = #"{"model":"m","temperature":1,"top_p":0.5,"messages":[{"role":"user","content":"x"}]}"#
        for credential in [chatGPT, .openAIKey("k")] {
            guard let (_, body) = outbound(inbound(json), target(credential)) else { return }
            XCTAssertNil(body["temperature"])
            XCTAssertNil(body["top_p"])
        }
    }

    func testSessionIDIsDeterministicPerConversation() {
        let a = #"{"model":"m","messages":[{"role":"user","content":"first"}],"metadata":{"user_id":"{\"session_id\":\"abc-1\"}"}}"#
        let b = #"{"model":"m","messages":[{"role":"user","content":"other"}],"metadata":{"user_id":"{\"session_id\":\"abc-1\"}"}}"#
        let c = #"{"model":"m","messages":[{"role":"user","content":"first"}],"metadata":{"user_id":"{\"session_id\":\"abc-2\"}"}}"#
        let ids = [a, b, c].compactMap { outbound(inbound($0))?.0.headers["session-id"] }
        XCTAssertEqual(ids.count, 3)
        XCTAssertEqual(ids[0], ids[1])
        XCTAssertNotEqual(ids[0], ids[2])
    }

    func testSmallModelServesHaikuRequestsOnly() {
        let haiku = #"{"model":"claude-haiku-4-5","messages":[{"role":"user","content":"title"}]}"#
        XCTAssertEqual(outbound(inbound(haiku), target(small: "gpt-5-mini"))?.1["model"], "gpt-5-mini")
        XCTAssertEqual(outbound(inbound(), target(small: "gpt-5-mini"))?.1["model"], "gpt-5.6-luna")
        XCTAssertEqual(outbound(inbound(haiku), target())?.1["model"], "gpt-5.6-luna")
    }

    func testAsRequestedModelIsUnsupported() {
        XCTAssertThrowsError(try adapter.upstreamRequest(inbound(), target: target(model: .asRequested))) {
            guard case AdapterError.unsupported(let message)? = $0 as? AdapterError else { return XCTFail("\($0)") }
            XCTAssertTrue(message.contains("named model"), message)
        }
    }

    func testOtherPathsAndMethodsAreUnsupported() {
        for (method, path) in [("POST", "/v1/messages/count_tokens"), ("GET", "/v1/models"), ("GET", "/v1/messages"),
                               ("POST", "/v1/messages/../complete")] {
            XCTAssertThrowsError(try adapter.upstreamRequest(inbound(method: method, path: path), target: target())) {
                XCTAssertEqual($0 as? AdapterError, .unsupported("OpenAI accounts can only serve POST /v1/messages"))
            }
        }
    }

    func testMalformedBodyIsRejected() {
        XCTAssertThrowsError(try adapter.upstreamRequest(inbound("{not json"), target: target())) {
            guard case AdapterError.malformedRequest? = $0 as? AdapterError else { return XCTFail("\($0)") }
        }
    }

    func testCredentialsAreValidatedWithoutBeingRepeated() {
        let bad: [Credential] = [.chatGPT(accessToken: "tok\r\nX-Evil: 1", accountID: "a"),
                                 .chatGPT(accessToken: "tok", accountID: ""), .openAIKey("sk-1\n2"),
                                 .claudeKey("sk-ant-secret"), .geminiKey("AIza-secret"), .clientOwn]
        for credential in bad {
            XCTAssertThrowsError(try adapter.upstreamRequest(inbound(), target: target(credential))) { error in
                let text = "\(error)"
                for secret in ["tok", "sk-1", "sk-ant-secret", "AIza-secret", "X-Evil"] {
                    XCTAssertFalse(text.contains(secret), text)
                }
            }
        }
    }

    // MARK: Outcome

    func testOutcomeForEveryStatusClass() {
        XCTAssertEqual(adapter.outcome(status: 200, headers: HTTPHeaders(), errorBody: Data(), now: now), .success)
        XCTAssertEqual(adapter.outcome(status: 401, headers: HTTPHeaders(), errorBody: Data(), now: now), .unauthorized)
        for status in [500, 502, 503, 504] {
            XCTAssertEqual(adapter.outcome(status: status, headers: HTTPHeaders(), errorBody: Data(), now: now), .transient)
        }
        for status in [400, 403, 404, 413] {
            XCTAssertEqual(adapter.outcome(status: status, headers: HTTPHeaders(),
                                           errorBody: data(#"{"detail":"Unsupported parameter: temperature"}"#),
                                           now: now), .other)
        }
    }

    func testUsageLimitReachedRestsTheAccountUntilItsReset() {
        let nested = #"{"error":{"type":"usage_limit_reached","message":"The usage limit has been reached","plan_type":"plus","resets_at":1797998979}}"#
        let flat = #"{"type":"usage_limit_reached","resets_at":1797998979}"#
        for body in [nested, flat] {
            XCTAssertEqual(adapter.outcome(status: 429, headers: HTTPHeaders(), errorBody: data(body), now: now),
                           .limited(until: Date(timeIntervalSince1970: 1_797_998_979)), body)
        }
        let noReset = #"{"error":{"type":"usage_limit_reached","message":"limit"}}"#
        XCTAssertEqual(adapter.outcome(status: 429, headers: HTTPHeaders(), errorBody: data(noReset), now: now),
                       .limited(until: nil))
    }

    func testQuotaCodesRestTheAccountWithoutAReset() {
        for code in ["spend_limit_reached", "insufficient_quota", "credit_balance_exhausted",
                     "organization_usage_limit_exceeded"] {
            let body = #"{"error":{"code":"\#(code)","type":"usage_limit_reached","message":"m","param":null,"resets_at":1797998979}}"#
            XCTAssertEqual(adapter.outcome(status: 429, headers: HTTPHeaders(), errorBody: data(body), now: now),
                           .limited(until: nil), code)
        }
    }

    func testUsageNotIncludedIsUnauthorized() {
        let body = #"{"error":{"type":"usage_not_included","message":"Your plan does not include Codex."}}"#
        XCTAssertEqual(adapter.outcome(status: 429, headers: HTTPHeaders(), errorBody: data(body), now: now),
                       .unauthorized)
    }

    func testOtherRateLimitsAreTransient() {
        for body in [#"{"error":{"code":"rate_limit_exceeded","type":"requests","message":"slow"}}"#,
                     #"{"detail":"Too many requests"}"#, "", "<html>busy</html>", #"{"error":"plain"}"#] {
            XCTAssertEqual(adapter.outcome(status: 429, headers: HTTPHeaders(), errorBody: data(body), now: now),
                           .transient, body)
        }
    }

    // MARK: Usage headers

    func testUsageHeadersBecomeTwoLabelledWindows() {
        let headers = HTTPHeaders([
            ("x-codex-primary-used-percent", "12.5"), ("x-codex-primary-window-minutes", "300"),
            ("x-codex-primary-reset-at", "1797998979"), ("x-codex-secondary-used-percent", "17"),
            ("x-codex-secondary-window-minutes", "10080"), ("x-codex-secondary-reset-at", "1798326411"),
            ("x-codex-plan-type", "plus"),
        ])
        XCTAssertEqual(adapter.usage(headers: headers, now: now), AccountUsageSample(windows: [
            UsageWindow(label: "5h", utilization: 0.125, resetsAt: Date(timeIntervalSince1970: 1_797_998_979)),
            UsageWindow(label: "7d", utilization: 0.17, resetsAt: Date(timeIntervalSince1970: 1_798_326_411)),
        ], at: now))
    }

    func testUsageHeadersFallBackToResetAfterAndClampHostileValues() {
        let headers = HTTPHeaders([
            ("x-codex-primary-used-percent", "250"), ("x-codex-primary-window-minutes", "60"),
            ("x-codex-primary-reset-after-seconds", "90"), ("x-codex-secondary-used-percent", "nan"),
        ])
        XCTAssertEqual(adapter.usage(headers: headers, now: now), AccountUsageSample(windows: [
            UsageWindow(label: "1h", utilization: 1, resetsAt: now.addingTimeInterval(90)),
        ], at: now))
        XCTAssertNil(adapter.usage(headers: HTTPHeaders([("x-ratelimit-remaining-requests", "10")]), now: now))
        XCTAssertNil(adapter.usage(headers: HTTPHeaders([("x-codex-primary-used-percent", "-3")]), now: now))
    }

    func testWindowLabels() {
        XCTAssertEqual(OpenAIAdapter.windowLabel(minutes: 300), "5h")
        XCTAssertEqual(OpenAIAdapter.windowLabel(minutes: 10080), "7d")
        XCTAssertEqual(OpenAIAdapter.windowLabel(minutes: 1440), "1d")
        XCTAssertEqual(OpenAIAdapter.windowLabel(minutes: 120), "2h")
        XCTAssertEqual(OpenAIAdapter.windowLabel(minutes: 1), "1h")
    }

    // MARK: Error replies

    func testErrorReplyMapsStatusesToAnthropicTypes() {
        let cases: [(Int, String, Int, String)] = [
            (400, #"{"detail":"Unsupported parameter: temperature"}"#, 400, "invalid_request_error"),
            (401, #"{"error":{"message":"bad token","type":"invalid_request_error","code":"invalid_api_key"}}"#,
             401, "authentication_error"),
            (403, #"{"detail":"forbidden"}"#, 403, "permission_error"),
            (404, #"{"error":{"message":"model not found","code":"model_not_found"}}"#, 404, "not_found_error"),
            (413, "", 413, "request_too_large"),
            (422, "", 400, "invalid_request_error"),
            (429, #"{"error":{"code":"rate_limit_exceeded","message":"slow"}}"#, 429, "rate_limit_error"),
            (429, #"{"error":{"type":"usage_not_included","message":"no"}}"#, 403, "permission_error"),
            (500, "oops", 500, "api_error"),
            (503, #"{"error":{"code":"server_is_overloaded","message":"busy"}}"#, 529, "overloaded_error"),
            (529, "", 529, "overloaded_error"),
        ]
        for (status, body, expectedStatus, type) in cases {
            let reply = adapter.errorReply(status: status, headers: HTTPHeaders(), body: data(body))
            let got = decodeError(reply)
            XCTAssertEqual(got.status, expectedStatus, "\(status) \(body)")
            XCTAssertEqual(got.type, type, "\(status) \(body)")
            XCTAssertEqual(reply?.headers["content-type"], "application/json")
        }
    }

    func testContextLengthBecomesPromptTooLong() {
        for (status, body) in [
            (400, #"{"error":{"code":"context_length_exceeded","message":"Your input exceeds the context window of this model.","param":"input","type":"invalid_request_error"}}"#),
            (400, #"{"detail":"Your input exceeds the context window of this model."}"#),
        ] {
            let got = decodeError(adapter.errorReply(status: status, headers: HTTPHeaders(), body: data(body)))
            XCTAssertEqual(got.status, 400)
            XCTAssertEqual(got.type, "invalid_request_error")
            XCTAssertTrue(got.message.hasPrefix("prompt is too long"), got.message)
        }
    }

    func testRateLimitReplyCarriesRetryAfterInWholeSeconds() {
        let body = data(#"{"error":{"code":"rate_limit_exceeded","message":"slow"}}"#)
        let fromHeader = adapter.errorReply(status: 429, headers: HTTPHeaders([("Retry-After", "2.2")]), body: body)
        XCTAssertEqual(fromHeader?.headers["retry-after"], "3")
        let fromMS = adapter.errorReply(status: 429, headers: HTTPHeaders([("retry-after-ms", "1500")]), body: body)
        XCTAssertEqual(fromMS?.headers["retry-after"], "2")
        let fromBody = adapter.errorReply(status: 429, headers: HTTPHeaders(),
                                          body: data(#"{"error":{"type":"usage_limit_reached","resets_in_seconds":61}}"#))
        XCTAssertEqual(fromBody?.headers["retry-after"], "61")
        let none = adapter.errorReply(status: 429, headers: HTTPHeaders([("retry-after", "Wed, 21 Oct 2015 07:28:00 GMT")]),
                                      body: body)
        XCTAssertNil(none?.headers["retry-after"])
        let notRateLimit = adapter.errorReply(status: 500, headers: HTTPHeaders([("retry-after", "5")]), body: Data())
        XCTAssertNil(notRateLimit?.headers["retry-after"])
    }

    func testErrorMessagesNeverCarryAccountIdsOrTokens() {
        let body = data(#"{"error":{"code":"rate_limit_exceeded","message":"Rate limit reached for gpt-5.1 in organization org-AAAbbb on tokens. Key sk-proj-abcdef1234 user user-XyZ123 token eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9.payload"}}"#)
        let got = decodeError(adapter.errorReply(status: 429, headers: HTTPHeaders(), body: body))
        for leak in ["org-AAAbbb", "sk-proj", "user-XyZ123", "eyJhbGci"] {
            XCTAssertFalse(got.message.contains(leak), got.message)
        }
        XCTAssertTrue(got.message.contains("Rate limit reached"), got.message)
    }

    // MARK: Transcoder

    func testTranscoderUsesTheRequestStreamFlagModelAndToolNames() throws {
        let long = "mcp__" + String(repeating: "y", count: 70)
        let json = """
        {"model":"claude-opus-4-5","stream":false,"messages":[{"role":"user","content":"x"}],
         "tools":[{"name":"\(long)","input_schema":{"type":"object"}}]}
        """
        guard var t = adapter.transcoder(for: inbound(json), target: target()) else { return XCTFail("no transcoder") }
        XCTAssertEqual(t.responseHeaders["content-type"], "application/json")
        let mapped = OpenAIToolNames.vendorName(for: long)
        let wire = """
        data: {"type":"response.created","response":{}}

        data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"call_1","name":"\(mapped)","arguments":""}}

        data: {"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","call_id":"call_1","name":"\(mapped)","arguments":"{}"}}

        data: {"type":"response.completed","response":{"usage":{"input_tokens":3,"output_tokens":2}}}


        """
        var out = t.feed(Data(wire.utf8))
        out += t.finish()
        let body = try JSONValue(data: out)
        XCTAssertEqual(body["model"], "gpt-5.6-luna")
        XCTAssertEqual(body["content"]?[0]?["name"]?.asString, long)
        XCTAssertEqual(body["stop_reason"], "tool_use")
    }

    func testTranscoderStreamsWhenAskedAndWhenTheBodyCannotBeRead() {
        let streamed = inbound(#"{"model":"m","stream":true,"messages":[{"role":"user","content":"x"}]}"#)
        for request in [streamed, inbound("{broken")] {
            let t = adapter.transcoder(for: request, target: target())
            XCTAssertEqual(t?.responseHeaders["content-type"], "text/event-stream")
            XCTAssertEqual(t?.responseHeaders["cache-control"], "no-cache")
        }
    }
}

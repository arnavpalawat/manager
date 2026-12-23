import XCTest
@testable import ManagerKit

final class ClaudeAdapterTests: XCTestCase {
    private let adapter = ClaudeAdapter()
    private let now = Date(timeIntervalSince1970: 1_780_000_000)
    private let pane = UUID()

    private func target(_ credential: Credential, model: TargetModel = .asRequested) -> ResolvedTarget {
        ResolvedTarget(account: Account(vendor: .claude, kind: .subscription, label: "Test"),
                       credential: credential, model: model)
    }

    private func request(path: String = "/v1/messages", query: String? = "beta=true", method: String = "POST",
                         headers: [(String, String)]? = nil, body: Data = Data("{}".utf8)) -> GatewayRequest {
        GatewayRequest(pane: pane, method: method, path: path, query: query,
                       headers: HTTPHeaders(headers ?? claudeCodeHeaders), body: body)
    }

    /// The header set Claude Code 2.1 sends, in its order.
    private let claudeCodeHeaders: [(String, String)] = [
        ("Host", "127.0.0.1:4100"),
        ("Accept", "application/json"),
        ("Authorization", "Bearer sk-ant-oat01-client"),
        ("Content-Type", "application/json"),
        ("User-Agent", "claude-cli/2.1.332 (external, cli)"),
        ("X-Stainless-Lang", "js"),
        ("anthropic-beta", "claude-code-20250219,oauth-2025-04-20,interleaved-thinking-2025-05-14"),
        ("anthropic-version", "2023-06-01"),
        ("x-app", "cli"),
        ("Accept-Encoding", "gzip, deflate, br"),
        ("Connection", "keep-alive"),
        ("Content-Length", "2"),
    ]

    private func names(_ h: HTTPHeaders) -> [String] { h.fields.map(\.name) }

    // MARK: URL and path

    func testBuildsAnthropicURLWithQueryPreserved() throws {
        let out = try adapter.upstreamRequest(request(), target: target(.claudeOAuth(token: "tok")))
        XCTAssertEqual(out.url.absoluteString, "https://api.anthropic.com/v1/messages?beta=true")
        XCTAssertEqual(out.method, "POST")
    }

    func testOmitsQuestionMarkWithoutQuery() throws {
        let out = try adapter.upstreamRequest(request(path: "/api/oauth/profile", query: nil, method: "GET"),
                                              target: target(.clientOwn))
        XCTAssertEqual(out.url.absoluteString, "https://api.anthropic.com/api/oauth/profile")
    }

    func testRejectsPathsOutsideTheAPIPrefixesAndHostileForms() {
        let hostile = ["/", "/v1", "/v2/messages", "v1/messages", "/internal/x", "/v1/../admin", "/v1/./messages",
                       "/api/%2e%2e/x", "/v1/messages#frag", "/v1/messages?x=1", "/v1/@evil.com",
                       "/v1/mess ages", "/v1/messages\r\nHost: evil", "/v1/é", "//evil.com/v1/messages",
                       "/v1/a:b"]
        for path in hostile {
            XCTAssertThrowsError(try adapter.upstreamRequest(request(path: path), target: target(.clientOwn)),
                                 path) { XCTAssertEqual($0 as? AdapterError, .unsupported("path not allowed")) }
        }
    }

    func testRejectsHostileQueriesAndMethods() {
        for query in ["a#b", "a b", "a\r\nb", "x=é"] {
            XCTAssertThrowsError(try adapter.upstreamRequest(request(query: query), target: target(.clientOwn)))
        }
        for method in ["post", "CONNECT", "TRACE", "GET /x", ""] {
            XCTAssertThrowsError(try adapter.upstreamRequest(request(method: method), target: target(.clientOwn)))
        }
    }

    func testHostNeverComesFromTheClient() throws {
        let headers = [("Host", "evil.example"), ("X-Forwarded-Host", "evil.example")]
        let out = try adapter.upstreamRequest(request(headers: headers), target: target(.clientOwn))
        XCTAssertEqual(out.url.host, "api.anthropic.com")
        XCTAssertNil(out.headers["host"])
    }

    // MARK: Headers

    func testDropsHopByHopHeadersAndKeepsTheRestInOrder() throws {
        let headers: [(String, String)] = [
            ("A-First", "1"), ("Host", "x"), ("Content-Length", "9"), ("Connection", "keep-alive, X-Secret-Hop"),
            ("Keep-Alive", "timeout=5"), ("Proxy-Authorization", "Basic abc"), ("Proxy-Connection", "x"),
            ("TE", "trailers"), ("Trailer", "x"), ("Transfer-Encoding", "chunked"), ("Upgrade", "h2c"),
            ("Accept-Encoding", "gzip"), ("Expect", "100-continue"), ("X-Secret-Hop", "drop me"),
            ("x-stainless-os", "MacOS"), ("X-Dup", "a"), ("x-dup", "b"), ("Z-Last", "z"),
        ]
        let out = try adapter.upstreamRequest(request(headers: headers), target: target(.clientOwn))
        XCTAssertEqual(out.headers.fields.map { "\($0.name)=\($0.value)" },
                       ["A-First=1", "x-stainless-os=MacOS", "X-Dup=a", "x-dup=b", "Z-Last=z"])
    }

    func testDropsFieldsThatCouldNotBeWrittenSafely() throws {
        let headers = [("Good", "1"), ("Bad Name", "2"), ("X-Inject", "a\r\nHost: evil"), ("X-Nul", "a\0b")]
        let out = try adapter.upstreamRequest(request(headers: headers), target: target(.clientOwn))
        XCTAssertEqual(names(out.headers), ["Good"])
    }

    func testOAuthCredentialReplacesOnlyAuthorization() throws {
        var headers = claudeCodeHeaders
        headers.append(("x-api-key", "sk-ant-api03-stray"))
        let out = try adapter.upstreamRequest(request(headers: headers),
                                              target: target(.claudeOAuth(token: "sk-ant-oat01-mine")))
        XCTAssertEqual(out.headers["authorization"], "Bearer sk-ant-oat01-mine")
        XCTAssertEqual(out.headers.values("authorization").count, 1)
        XCTAssertNil(out.headers["x-api-key"])
        XCTAssertEqual(names(out.headers), ["Accept", "Authorization", "Content-Type", "User-Agent",
                                            "X-Stainless-Lang", "anthropic-beta", "anthropic-version", "x-app"])
        XCTAssertEqual(out.headers["anthropic-beta"],
                       "claude-code-20250219,oauth-2025-04-20,interleaved-thinking-2025-05-14")
        XCTAssertEqual(out.headers["anthropic-version"], "2023-06-01")
    }

    func testOAuthCredentialIsAddedWhenClientSentNone() throws {
        let out = try adapter.upstreamRequest(request(headers: [("anthropic-version", "2023-06-01")]),
                                              target: target(.claudeOAuth(token: "tok")))
        XCTAssertEqual(out.headers.fields, [.init(name: "anthropic-version", value: "2023-06-01"),
                                            .init(name: "authorization", value: "Bearer tok")])
    }

    func testAPIKeyCredentialRemovesAuthorizationAndTheOAuthBeta() throws {
        let out = try adapter.upstreamRequest(request(), target: target(.claudeKey("sk-ant-api03-key")))
        XCTAssertNil(out.headers["authorization"])
        XCTAssertEqual(out.headers.values("x-api-key"), ["sk-ant-api03-key"])
        XCTAssertEqual(out.headers["anthropic-beta"], "claude-code-20250219,interleaved-thinking-2025-05-14")
    }

    func testAPIKeyCredentialReplacesAClientKey() throws {
        let headers = [("X-Api-Key", "client"), ("authorization", "Bearer x"), ("Authorization", "Bearer y")]
        let out = try adapter.upstreamRequest(request(headers: headers), target: target(.claudeKey("mine")))
        XCTAssertEqual(out.headers.fields, [.init(name: "X-Api-Key", value: "mine")])
    }

    func testClientOwnCredentialLeavesAuthHeadersExactlyAsSent() throws {
        let headers = [("Authorization", "Bearer client"), ("x-api-key", "k"),
                       ("anthropic-beta", "oauth-2025-04-20")]
        let out = try adapter.upstreamRequest(request(headers: headers), target: target(.clientOwn))
        XCTAssertEqual(out.headers, HTTPHeaders(headers))
    }

    func testOtherVendorsCredentialsAreRefused() {
        let foreign: [Credential] = [.openAIKey("k"), .chatGPT(accessToken: "t", accountID: "a"),
                                     .geminiKey("k"), .geminiOAuth(accessToken: "t", projectID: "p")]
        for credential in foreign {
            XCTAssertThrowsError(try adapter.upstreamRequest(request(), target: target(credential))) {
                XCTAssertEqual($0 as? AdapterError, .unsupported("credential is not for Anthropic"))
            }
        }
    }

    func testUnusableSecretsAreRefusedWithoutEchoingThem() {
        for secret in ["", "has space", "line\r\nbreak", "tok\u{0}", "tøk"] {
            for credential in [Credential.claudeOAuth(token: secret), .claudeKey(secret)] {
                XCTAssertThrowsError(try adapter.upstreamRequest(request(), target: target(credential))) { error in
                    XCTAssertEqual(error as? AdapterError, .unsupported("unusable stored credential"))
                    if !secret.isEmpty { XCTAssertFalse(String(describing: error).contains(secret)) }
                }
            }
        }
    }

    // MARK: anthropic-beta editing

    func testOAuthBetaRemovalInEveryPosition() {
        let cases: [(String, String?)] = [
            ("oauth-2025-04-20,a,b", "a,b"),
            ("a,oauth-2025-04-20,b", "a,b"),
            ("a,b,oauth-2025-04-20", "a,b"),
            ("oauth-2025-04-20", nil),
            ("a, oauth-2025-04-20 , b", "a,b"),
            ("  oauth-2025-04-20  ", nil),
            ("a,,oauth-2025-04-20", "a"),
            ("OAuth-2025-04-20,a", "a"),
            ("a, b ,c", "a, b ,c"),
            ("oauth-2025-04-200,a", "oauth-2025-04-200,a"),
        ]
        for (value, expected) in cases {
            let input = HTTPHeaders([("x", "1"), ("Anthropic-Beta", value), ("y", "2")])
            let edited = ClaudeAdapter.removingBeta("oauth-2025-04-20", from: input)
            XCTAssertEqual(edited["anthropic-beta"], expected, value)
            XCTAssertEqual(edited.fields.first?.name, "x")
            XCTAssertEqual(edited.fields.last?.name, "y")
            if let expected { XCTAssertEqual(edited.fields[1], .init(name: "Anthropic-Beta", value: expected)) }
        }
    }

    func testOAuthBetaRemovedFromEachRepeatedField() {
        let edited = ClaudeAdapter.removingBeta("oauth-2025-04-20", from: HTTPHeaders([
            ("anthropic-beta", "a"), ("anthropic-beta", "oauth-2025-04-20"), ("anthropic-beta", "b,oauth-2025-04-20"),
        ]))
        XCTAssertEqual(edited.values("anthropic-beta"), ["a", "b"])
    }

    // MARK: Body

    func testBodyIsForwardedByteForByteWhenModelIsAsRequested() throws {
        let text = #"{ "model" : "claude-opus-4","# + "\n\t" + #""x":[1,2.50,"é"], "unknown_field":{"k":null} }"#
        let raw = Data(text.utf8)
        let out = try adapter.upstreamRequest(request(body: raw), target: target(.claudeOAuth(token: "t")))
        XCTAssertEqual(out.body, raw)
    }

    func testBodyOfNonJSONIsUntouchedWhenModelIsAsRequested() throws {
        let raw = Data([0xFF, 0x00, 0x7B])
        let out = try adapter.upstreamRequest(request(body: raw), target: target(.clientOwn))
        XCTAssertEqual(out.body, raw)
    }

    func testNamedModelReplacesOnlyTheTopLevelValue() throws {
        let raw = """
        {"system":[{"type":"text","text":"say \\"model\\": \\"x\\" {\\"model\\":1}"}],\
        "metadata":{"model":"nested"},"messages":[{"role":"user","content":"\\"model\\":\\"y\\""}],\
         "model" :  "claude-sonnet-4-5" ,"tools":[{"model":"t"}],"max_tokens":32000}
        """
        let expected = raw.replacingOccurrences(of: "\"claude-sonnet-4-5\"", with: "\"claude-opus-4-1\"")
        let named = target(.claudeOAuth(token: "t"), model: .named("claude-opus-4-1"))
        let out = try adapter.upstreamRequest(request(body: Data(raw.utf8)), target: named)
        XCTAssertEqual(String(decoding: out.body, as: UTF8.self), expected)
    }

    func testNamedModelReplacesNonStringAndEscapedKeyValues() throws {
        let raw = #"{"a":{"b":[{}]},"mod\u0065l":null,"model":[1,{"x":"]"}],"z":true}"#
        let out = try adapter.upstreamRequest(request(path: "/v1/messages/count_tokens", body: Data(raw.utf8)),
                                              target: target(.clientOwn, model: .named("m-1")))
        XCTAssertEqual(String(decoding: out.body, as: UTF8.self),
                       #"{"a":{"b":[{}]},"mod\u0065l":"m-1","model":"m-1","z":true}"#)
    }

    func testNamedModelIsInsertedWhenAbsent() throws {
        for (raw, expected) in [("{}", #"{"model":"m"}"#), (#" {"a":1}"#, #" {"model":"m","a":1}"#)] {
            let out = try adapter.upstreamRequest(request(body: Data(raw.utf8)),
                                                  target: target(.clientOwn, model: .named("m")))
            XCTAssertEqual(String(decoding: out.body, as: UTF8.self), expected)
            XCTAssertNotNil(try JSONSerialization.jsonObject(with: out.body) as? [String: Any])
        }
    }

    func testNamedModelLeavesOtherEndpointsUntouched() throws {
        let raw = Data(#"{"model":"x"}"#.utf8)
        for (path, method) in [("/v1/models", "GET"), ("/api/event_logging/batch", "POST"), ("/v1/messages", "GET")] {
            let out = try adapter.upstreamRequest(request(path: path, method: method, body: raw),
                                                  target: target(.clientOwn, model: .named("m")))
            XCTAssertEqual(out.body, raw, path)
        }
    }

    func testNamedModelRejectsBodiesThatAreNotJSONObjects() {
        for raw in ["", "[1]", "\"model\"", "{\"model\":", "{\"model\":\"x\"} trailing", "not json"] {
            XCTAssertThrowsError(try adapter.upstreamRequest(request(body: Data(raw.utf8)),
                                                             target: target(.clientOwn, model: .named("m"))), raw) {
                XCTAssertEqual($0 as? AdapterError, .malformedRequest("request body is not a JSON object"))
            }
        }
    }

    func testNamedModelRejectsUTF16JSON() {
        let raw = #"{"model":"x"}"#.data(using: .utf16)!
        XCTAssertThrowsError(try adapter.upstreamRequest(request(body: raw),
                                                         target: target(.clientOwn, model: .named("m")))) {
            XCTAssertEqual($0 as? AdapterError, .malformedRequest("request body is not UTF-8 JSON"))
        }
    }

    func testInvalidNamedModelIsRefused() {
        let body = Data(#"{"model":"x"}"#.utf8)
        XCTAssertThrowsError(try adapter.upstreamRequest(request(body: body),
                                                         target: target(.clientOwn, model: .named("a\",\"b"))))
    }

    // MARK: Foreign thinking

    private let claudeSignature = "EqQBCkgIARABGAIiQL7Xk3m+real/claude+sig=="
    private let openAISignature = "mgr1.openai.eyJiIjoiYXBpIn0"
    private let geminiSignature = "mgr1.gemini.api.U0lH"

    private func thinking(_ text: String, _ signature: String?) -> JSONValue {
        var o: JSONObject = ["type": "thinking", "thinking": .string(text)]
        if let signature { o["signature"] = .string(signature) }
        return .object(o)
    }

    private func messagesBody(_ messages: [JSONValue], extra: JSONObject = [:]) -> Data {
        var o: JSONObject = ["model": "claude-sonnet-4-5", "max_tokens": 1024, "messages": .array(messages)]
        for (key, value) in extra { o[key] = value }
        return JSONValue.object(o).serialized()
    }

    private func forwarded(_ body: Data, path: String = "/v1/messages",
                           model: TargetModel = .asRequested) throws -> Data {
        try adapter.upstreamRequest(request(path: path, body: body), target: target(.clientOwn, model: model)).body
    }

    func testBodyWithoutMarkersIsForwardedByteForByteEvenWithRealThinking() throws {
        let text = #"{ "model":"m", "messages":[{"role":"assistant","content":[{"type":"thinking","#
            + #""thinking":"t","signature" : "EqQB/x=="},{"type":"redacted_thinking","data":"EmwK"}]}],"#
            + "\n" + #" "thinking":{"type":"enabled","budget_tokens":2048}, "x":[1.50,"é"] }"#
        let raw = Data(text.utf8)
        XCTAssertFalse(ClaudeAdapter.containsForeignThinkingMarker(raw))
        XCTAssertEqual(try forwarded(raw), raw)
    }

    func testMarkerOnlyInUserTextLeavesTheBodyAsSent() throws {
        let raw = messagesBody([
            ["role": "user", "content": "explain the mgr1.openai. prefix and \"signature\": \"\" in JSON"],
            ["role": "assistant", "content": [thinking("t", claudeSignature), ["type": "text", "text": "ok"]]],
        ])
        XCTAssertTrue(ClaudeAdapter.containsForeignThinkingMarker(raw))
        let out = try forwarded(raw)
        XCTAssertEqual(try JSONValue(data: out), try JSONValue(data: raw))
        XCTAssertEqual(out, raw)
    }

    func testMarkerScanAcceptsWhitespaceAroundTheColon() {
        for text in [#"{"signature":""}"#, #"{"signature" : "" }"#, "{\"signature\"\n:\t\"\"}"] {
            XCTAssertTrue(ClaudeAdapter.containsForeignThinkingMarker(Data(text.utf8)), text)
        }
        for text in [#"{"signature":"x"}"#, #"{"signature":"\"\""}"#, #"{"signatures":""}"#, "mgr1", ""] {
            XCTAssertFalse(ClaudeAdapter.containsForeignThinkingMarker(Data(text.utf8)), text)
        }
    }

    func testForeignAndEmptySignatureThinkingIsRemovedAtEveryPosition() throws {
        let call: JSONValue = ["type": "tool_use", "id": "call_abc", "name": "Read", "input": ["path": "a"]]
        let raw = messagesBody([
            ["role": "user", "content": "hi"],
            ["role": "assistant", "content": [thinking("a", openAISignature), ["type": "text", "text": "one"]]],
            ["role": "user", "content": "more"],
            ["role": "assistant", "content": [["type": "text", "text": "two"], thinking("b", ""), call]],
            ["role": "user", "content": [["type": "tool_result", "tool_use_id": "call_abc", "content": "x"]]],
            ["role": "assistant", "content": [["type": "text", "text": "three"], thinking("c", geminiSignature),
                                              thinking("d", nil)]],
            ["role": "user", "content": "last"],
        ])
        let out = try JSONValue(data: try forwarded(raw))
        let expected = try JSONValue(data: messagesBody([
            ["role": "user", "content": "hi"],
            ["role": "assistant", "content": [["type": "text", "text": "one"]]],
            ["role": "user", "content": "more"],
            ["role": "assistant", "content": [["type": "text", "text": "two"], call]],
            ["role": "user", "content": [["type": "tool_result", "tool_use_id": "call_abc", "content": "x"]]],
            ["role": "assistant", "content": [["type": "text", "text": "three"]]],
            ["role": "user", "content": "last"],
        ]))
        XCTAssertEqual(out, expected)
    }

    func testRealClaudeThinkingIsKeptNextToRemovedForeignThinking() throws {
        let raw = messagesBody([
            ["role": "user", "content": "hi"],
            ["role": "assistant", "content": [thinking("mine", claudeSignature), thinking("theirs", geminiSignature),
                                              ["type": "text", "text": "ok"]]],
            ["role": "user", "content": "go"],
        ], extra: ["thinking": ["type": "enabled", "budget_tokens": 4096]])
        let out = try JSONValue(data: try forwarded(raw))
        XCTAssertEqual(out["messages"]?[1]?["content"],
                       [thinking("mine", claudeSignature), ["type": "text", "text": "ok"]])
        XCTAssertEqual(out["thinking"], ["type": "enabled", "budget_tokens": 4096])
    }

    func testOnlyAssistantMessagesAreEdited() throws {
        // Thinking in a user message is not ours to judge; Anthropic decides what to do with it.
        let raw = messagesBody([["role": "user", "content": [thinking("odd", openAISignature)]]])
        XCTAssertEqual(try forwarded(raw), raw)
    }

    func testRedactedThinkingIsRemovedOnlyWhenForeign() throws {
        let raw = messagesBody([
            ["role": "user", "content": "hi"],
            ["role": "assistant", "content": [
                ["type": "redacted_thinking", "data": "mgr1.openai.abc"],
                ["type": "redacted_thinking", "data": "EmwKAhgBEgy"],
                ["type": "text", "text": "ok"],
            ]],
            ["role": "user", "content": "go"],
        ])
        let out = try JSONValue(data: try forwarded(raw))
        XCTAssertEqual(out["messages"]?[1]?["content"],
                       [["type": "redacted_thinking", "data": "EmwKAhgBEgy"], ["type": "text", "text": "ok"]])
    }

    func testAssistantMessageLeftEmptyGetsAPlaceholder() throws {
        let raw = messagesBody([
            ["role": "user", "content": "hi"],
            ["role": "assistant", "content": [thinking("only thoughts", "")]],
            ["role": "user", "content": "again"],
        ])
        let out = try JSONValue(data: try forwarded(raw))
        XCTAssertEqual(out["messages"]?[1], ["role": "assistant",
                                              "content": [["type": "text", "text": "(no visible reply)"]]])
        XCTAssertEqual(out["messages"]?.asArray?.count, 3)
    }

    func testStrippingKeepsMemberOrderAndComposesWithModelReplacement() throws {
        let raw = messagesBody([
            ["role": "user", "content": "hi"],
            ["role": "assistant", "content": [thinking("x", openAISignature), ["type": "text", "text": "ok"]]],
            ["role": "user", "content": "go"],
        ], extra: ["metadata": ["user_id": "u"], "stream": true])
        let out = try forwarded(raw, model: .named("claude-opus-4-1"))
        let text = String(decoding: out, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix(#"{"model":"claude-opus-4-1","max_tokens":1024,"messages":["#), text)
        XCTAssertTrue(text.hasSuffix(#","metadata":{"user_id":"u"},"stream":true}"#), text)
        let json = try JSONValue(data: out)
        XCTAssertEqual(json["model"], "claude-opus-4-1")
        XCTAssertEqual(json["messages"]?[1]?["content"], [["type": "text", "text": "ok"]])
        XCTAssertFalse(text.contains("mgr1."))
    }

    func testNonJSONBodyWithAMarkerIsForwardedUnchanged() throws {
        for raw in [Data("not json mgr1.openai.x".utf8), Data(#"{"signature":"" broken"#.utf8),
                    Data([0xFF, 0x6D, 0x67, 0x72, 0x31, 0x2E])] {
            XCTAssertEqual(try forwarded(raw), raw)
        }
    }

    func testCountTokensIsStrippedToo() throws {
        let raw = messagesBody([
            ["role": "user", "content": "hi"],
            ["role": "assistant", "content": [thinking("x", geminiSignature), ["type": "text", "text": "ok"]]],
        ])
        let out = try JSONValue(data: try forwarded(raw, path: "/v1/messages/count_tokens"))
        XCTAssertEqual(out["messages"]?[1]?["content"], [["type": "text", "text": "ok"]])
    }

    func testOtherEndpointsAndMethodsAreNeverStripped() throws {
        let raw = messagesBody([["role": "assistant", "content": [thinking("x", openAISignature)]]])
        for (path, method) in [("/v1/messages/batches", "POST"), ("/api/event_logging/batch", "POST"),
                               ("/v1/messages", "PUT")] {
            let out = try adapter.upstreamRequest(request(path: path, method: method, body: raw),
                                                  target: target(.clientOwn))
            XCTAssertEqual(out.body, raw, path)
        }
    }

    // MARK: Outcome

    private func headers(_ pairs: [(String, String)]) -> HTTPHeaders { HTTPHeaders(pairs) }

    private func classify(_ status: Int, _ h: HTTPHeaders = HTTPHeaders(), body: String = "") -> UpstreamOutcome {
        adapter.outcome(status: status, headers: h, errorBody: Data(body.utf8), now: now)
    }

    private func errorBody(_ type: String, _ message: String) -> String {
        #"{"type":"error","error":{"type":""# + type + #"","message":""# + message + #""},"request_id":"req_1"}"#
    }

    func testSuccessForAny2xx() {
        for status in [200, 201, 204, 299] {
            XCTAssertEqual(classify(status), .success)
        }
    }

    func testRejectedPlanLimitUsesTheUnifiedReset() {
        let h = headers([
            ("anthropic-ratelimit-unified-status", "rejected"),
            ("anthropic-ratelimit-unified-representative-claim", "five_hour"),
            ("anthropic-ratelimit-unified-reset", "1780003600"),
            ("anthropic-ratelimit-unified-5h-status", "rejected"),
            ("anthropic-ratelimit-unified-5h-utilization", "1.0"),
            ("anthropic-ratelimit-unified-5h-reset", "1780003600"),
            ("anthropic-ratelimit-unified-7d-status", "allowed"),
            ("anthropic-ratelimit-unified-7d-reset", "1780500000"),
            ("anthropic-ratelimit-unified-overage-status", "rejected"),
        ])
        XCTAssertEqual(adapter.outcome(status: 429, headers: h, errorBody: Data(), now: now),
                       .limited(until: Date(timeIntervalSince1970: 1_780_003_600)))
    }

    func testRejectedWindowWithoutOverallResetUsesLatestRejectedWindowReset() {
        let h = headers([
            ("Anthropic-Ratelimit-Unified-5h-Status", "rejected"),
            ("anthropic-ratelimit-unified-5h-reset", "1780003600"),
            ("anthropic-ratelimit-unified-7d-status", " Rejected "),
            ("anthropic-ratelimit-unified-7d-reset", "1780500000"),
            ("anthropic-ratelimit-unified-7d_opus-status", "allowed"),
            ("anthropic-ratelimit-unified-7d_opus-reset", "1790000000"),
        ])
        XCTAssertEqual(adapter.outcome(status: 429, headers: h, errorBody: Data(), now: now),
                       .limited(until: Date(timeIntervalSince1970: 1_780_500_000)))
    }

    func testRejectedWithoutAnyUsableResetIsLimitedWithNilDate() {
        let h = headers([("anthropic-ratelimit-unified-status", "rejected"),
                         ("anthropic-ratelimit-unified-reset", "soon")])
        XCTAssertEqual(adapter.outcome(status: 429, headers: h, errorBody: Data(), now: now), .limited(until: nil))
    }

    func testOverageRejectedAloneIsAnOrdinaryThrottle() {
        let h = headers([("anthropic-ratelimit-unified-status", "allowed_warning"),
                         ("anthropic-ratelimit-unified-overage-status", "rejected"),
                         ("retry-after", "600")])
        XCTAssertEqual(adapter.outcome(status: 429, headers: h, errorBody: Data(), now: now), .transient)
    }

    func testSubscriptionThrottleWithoutRejectionIsTransient() {
        let h = headers([("anthropic-ratelimit-unified-status", "allowed"), ("retry-after", "5")])
        XCTAssertEqual(adapter.outcome(status: 429, headers: h, errorBody: Data(), now: now), .transient)
    }

    func testAPIKeyLongRetryAfterIsLimited() {
        let h = headers([("anthropic-ratelimit-requests-limit", "50"), ("anthropic-ratelimit-requests-remaining", "0"),
                         ("anthropic-ratelimit-tokens-reset", "2026-06-01T00:00:00Z"), ("retry-after", "3600")])
        XCTAssertEqual(adapter.outcome(status: 429, headers: h, errorBody: Data(), now: now),
                       .limited(until: now.addingTimeInterval(3600)))
    }

    func testAPIKeyShortOrMissingOrGarbageRetryAfterIsTransient() {
        for value in ["60", "1", "0", "-500", "1e9", "Wed, 21 Oct 2026 07:28:00 GMT", "9999999999", ""] {
            let h = headers([("anthropic-ratelimit-requests-remaining", "0"), ("retry-after", value)])
            XCTAssertEqual(classify(429, h), .transient, value)
        }
        XCTAssertEqual(classify(429), .transient)
    }

    func testUnauthorized401() {
        XCTAssertEqual(classify(401, body: errorBody("authentication_error", "Invalid bearer token")), .unauthorized)
        XCTAssertEqual(classify(401), .unauthorized)
    }

    func testRevokedOAuth403IsUnauthorizedAndOther403IsOther() {
        let revoked = errorBody("permission_error", "OAuth token has been revoked. Please obtain a new token.")
        XCTAssertEqual(classify(403, body: revoked), .unauthorized)
        let plain = errorBody("permission_error",
                              "Your API key does not have permission to use the specified resource.")
        XCTAssertEqual(classify(403, body: plain), .other)
        XCTAssertEqual(classify(403, body: errorBody("forbidden", "OAuth revoked")), .other)
        for garbage in ["", "<html>403</html>", "[]", #"{"error":"permission_error"}"#] {
            XCTAssertEqual(classify(403, body: garbage), .other, garbage)
        }
    }

    func testTransientStatuses() {
        for status in [408, 409, 500, 502, 503, 504, 529, 599] {
            XCTAssertEqual(classify(status), .transient, "\(status)")
        }
    }

    func testEverythingElseIsOther() {
        for status in [100, 301, 304, 400, 404, 413, 422, 600, -1] {
            XCTAssertEqual(classify(status), .other, "\(status)")
        }
    }

    // MARK: Usage

    func testUsageReadsBothWindows() {
        let h = headers([
            ("anthropic-ratelimit-unified-status", "allowed"),
            ("anthropic-ratelimit-unified-5h-status", "allowed"),
            ("anthropic-ratelimit-unified-5h-utilization", "0.12"),
            ("anthropic-ratelimit-unified-5h-reset", "1780003600"),
            ("anthropic-ratelimit-unified-7d-status", "allowed"),
            ("anthropic-ratelimit-unified-7d-utilization", "0.57"),
            ("anthropic-ratelimit-unified-7d-reset", "1780500000"),
        ])
        XCTAssertEqual(adapter.usage(headers: h, now: now), AccountUsageSample(windows: [
            UsageWindow(label: "5h", utilization: 0.12, resetsAt: Date(timeIntervalSince1970: 1_780_003_600)),
            UsageWindow(label: "7d", utilization: 0.57, resetsAt: Date(timeIntervalSince1970: 1_780_500_000)),
        ], at: now))
    }

    func testUsageWithoutTheFiveHourWindow() {
        let h = headers([("anthropic-ratelimit-unified-7d-utilization", "0.9"),
                         ("anthropic-ratelimit-unified-7d-reset", "1780500000")])
        let reset = Date(timeIntervalSince1970: 1_780_500_000)
        XCTAssertEqual(adapter.usage(headers: h, now: now)?.windows,
                       [UsageWindow(label: "7d", utilization: 0.9, resetsAt: reset)])
    }

    func testUsageIgnoresGarbageValues() {
        let h = headers([
            ("anthropic-ratelimit-unified-5h-utilization", "abc"),
            ("anthropic-ratelimit-unified-5h-reset", "1780003600"),
            ("anthropic-ratelimit-unified-7d-utilization", "1.7"),
            ("anthropic-ratelimit-unified-7d-reset", "tomorrow"),
        ])
        XCTAssertEqual(adapter.usage(headers: h, now: now)?.windows,
                       [UsageWindow(label: "7d", utilization: 1, resetsAt: nil)])
        for bad in ["nan", "inf", "-inf", "", " "] {
            let h = headers([("anthropic-ratelimit-unified-5h-utilization", bad)])
            XCTAssertNil(adapter.usage(headers: h, now: now), bad)
        }
        let negativeReset = headers([("anthropic-ratelimit-unified-5h-utilization", "-0.5"),
                                     ("anthropic-ratelimit-unified-5h-reset", "-1")])
        XCTAssertEqual(adapter.usage(headers: negativeReset, now: now)?.windows,
                       [UsageWindow(label: "5h", utilization: 0)])
    }

    func testUsageIsNilForAPIKeyReplies() {
        let h = headers([("anthropic-ratelimit-requests-limit", "50"),
                         ("anthropic-ratelimit-tokens-remaining", "1000")])
        XCTAssertNil(adapter.usage(headers: h, now: now))
        XCTAssertNil(adapter.usage(headers: HTTPHeaders(), now: now))
    }

    // MARK: Relay

    func testRepliesAreRelayedUntouched() {
        XCTAssertNil(adapter.transcoder(for: request(), target: target(.clientOwn)))
        XCTAssertNil(adapter.errorReply(status: 429, headers: HTTPHeaders(), body: Data("x".utf8)))
    }
}

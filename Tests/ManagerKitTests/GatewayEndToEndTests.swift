import XCTest
@testable import ManagerKit

/// The account gateway end to end: a real GatewayServer on loopback in front of a real
/// GatewayCore, the real vendor adapters and credential resolver, wired as
/// GatewayController.prepare() wires them. Only the vendors are scripted (E2EUpstream) and the
/// clock is injected. Requests are made with URLSession the way Claude Code makes them, and
/// every test checks both what the vendor received and what the client got back.
final class GatewayEndToEndTests: XCTestCase {
    private var h: E2EHarness!
    private let pane = UUID()

    private let tokenA = "sk-ant-oat01-E2EaccountAtoken7Qx2LmN9pRs4TuV6wYz"
    private let tokenB = "sk-ant-oat01-E2EaccountBtoken3Hj8KdF5gS1aZx0cVb"
    private let claudeKey = "sk-ant-api03-E2Eclaudekey5Tg7Yh9Uj2Ik4Ol6Pm8Nq"
    private let openAIKey = "sk-proj-E2EopenAIkey1Ab3Cd5Ef7Gh9Ij2Kl4Mn6Op"
    private let geminiKey = "AIzaSyE2EgeminiKey0123456789abcdefghij"
    private let geminiSignature = "CiQBjz1rX2E2EthoughtSignatureAAAABBBBCCCCDDDD=="

    private var start: Date { E2EHarness.start }

    override func setUpWithError() throws {
        try super.setUpWithError()
        h = try E2EHarness()
    }

    override func tearDown() {
        // Every scenario doubles as a hygiene check: nothing a client saw may carry a secret.
        h?.assertNoSecretsLeaked()
        h?.shutdown()
        h = nil
        super.tearDown()
    }

    // MARK: Helpers

    private func route(_ name: String, _ targets: [RouteTarget]) -> Route { Route(name: name, chain: targets) }

    private func use(_ accounts: [Account], _ routes: [Route], default selection: RouteSelection? = nil,
                     overrides: [UUID: RouteSelection] = [:]) {
        h.config.set(h.snapshot(accounts: accounts, routes: routes, default: selection ?? .route(routes[0].id),
                                overrides: overrides))
    }

    private func messages(_ pane: UUID? = nil, _ body: Data = E2EBodies.messages(),
                          extraHeaders: [(String, String)] = []) async throws -> E2EResponse {
        try await h.send(h.claudeCodeRequest(pane: pane ?? self.pane, body: body, extraHeaders: extraHeaders))
    }

    private func json(_ request: OutboundRequest) throws -> JSONValue { try JSONValue(data: request.body) }

    private func bearer(_ request: OutboundRequest) -> String? {
        request.headers["authorization"].map { String($0.dropFirst("Bearer ".count)) }
    }

    private func claudeStream(_ extra: [(String, String)] = []) -> E2EReply {
        .sse(E2EBodies.anthropicStream(), headers: [("content-type", "text/event-stream")] + extra)
    }

    private func planLimit(reset: Date) -> E2EReply {
        .body(429, headers: E2EBodies.planLimitHeaders(reset: reset), E2EBodies.anthropicRateLimitBody)
    }

    private func served(_ account: Account, model: String = E2EHarness.claudeModel) -> GatewayEvent {
        .served(pane: pane, account: account.id, model: model)
    }

    // MARK: 1. Claude pass-through

    func testClaudeSubscriptionRelaysWithTheAccountTokenAndStreamsIncrementally() async throws {
        let a = try h.account(.claude, .subscription, "Claude A", secret: tokenA)
        use([a], [route("Main", [RouteTarget(accountID: a.id)])])
        let chunks = E2EBodies.anthropicStream()
        let gate = E2EGate()
        h.upstream.enqueue(E2EReply(200, headers: [
            ("content-type", "text/event-stream"), ("request-id", "req_e2e_1"), ("connection", "keep-alive"),
            ("transfer-encoding", "chunked"), ("content-length", "99999"), ("content-encoding", "gzip"),
        ], steps: [.chunk(Data(chunks[0].utf8)), .wait(gate)] + chunks.dropFirst().map { .chunk(Data($0.utf8)) }))

        let body = E2EBodies.messages()
        let (bytes, response) = try await h.session.bytes(for: h.claudeCodeRequest(pane: pane, body: body))
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertEqual(http.value(forHTTPHeaderField: "content-type"), "text/event-stream")
        XCTAssertEqual(http.value(forHTTPHeaderField: "request-id"), "req_e2e_1")
        XCTAssertNil(http.value(forHTTPHeaderField: "content-encoding"))
        let firstChunk = Data(chunks[0].utf8)
        var received = Data()
        var firstArrivedWhileUpstreamWaited = false
        for try await byte in bytes {
            received.append(byte)
            if received.count == firstChunk.count {
                firstArrivedWhileUpstreamWaited = !gate.isOpen && h.upstream.endings[0] == nil
                gate.open()
            }
        }
        h.capture(E2EResponse(status: http.statusCode, headers: [:], body: received))
        XCTAssertTrue(firstArrivedWhileUpstreamWaited, "the first chunk reached the client before upstream finished")
        XCTAssertFalse(gate.timedOut)
        XCTAssertEqual(received, Data(chunks.joined().utf8), "SSE bytes are relayed unchanged")

        XCTAssertEqual(h.upstream.count, 1)
        let out = try XCTUnwrap(h.upstream.requests.first)
        XCTAssertEqual(out.method, "POST")
        XCTAssertEqual(out.url.absoluteString, "https://api.anthropic.com/v1/messages?beta=true")
        XCTAssertEqual(out.headers.values("authorization"), ["Bearer " + tokenA])
        XCTAssertNil(out.headers["x-api-key"])
        XCTAssertEqual(out.headers["anthropic-beta"], E2EBodies.betas)
        XCTAssertEqual(out.headers["anthropic-version"], "2023-06-01")
        XCTAssertEqual(out.headers["user-agent"], "claude-cli/2.1.332 (external, sdk-cli)")
        XCTAssertEqual(out.headers["x-app"], "cli")
        XCTAssertEqual(out.headers["content-type"], "application/json")
        for dropped in ["host", "connection", "content-length", "keep-alive", "transfer-encoding", "accept-encoding"] {
            XCTAssertNil(out.headers[dropped], "\(dropped) must not be forwarded")
        }
        XCTAssertFalse(out.headers.fields.contains { $0.value.contains(E2EHarness.clientToken) })
        XCTAssertEqual(out.body, body, "body bytes are forwarded unchanged")
        XCTAssertFalse(out.url.absoluteString.contains(h.serverSecret ?? "-"))
        XCTAssertEqual(h.events.all, [served(a)])
        XCTAssertEqual(h.core.state, RouterState())
    }

    func testHopByHopHeadersAndThoseNamedByConnectionAreNotForwarded() async throws {
        let a = try h.account(.claude, .subscription, "Claude A", secret: tokenA)
        use([a], [route("Main", [RouteTarget(accountID: a.id)])])
        h.upstream.enqueue(claudeStream())
        let body = String(decoding: E2EBodies.messages(), as: UTF8.self)
        let client = try E2ERawClient(port: h.port)
        client.send("POST \(h.prefix(pane))/v1/messages?beta=true HTTP/1.1\r\nHost: 127.0.0.1:\(h.port)\r\n"
            + "Authorization: Bearer \(E2EHarness.clientToken)\r\nx-api-key: sk-ant-api03-client-stray-key\r\n"
            + "anthropic-version: 2023-06-01\r\nConnection: keep-alive, x-hop-private\r\nx-hop-private: 1\r\n"
            + "Keep-Alive: timeout=5\r\nTE: trailers\r\nProxy-Authorization: Basic Zm9vOmJhcg==\r\n"
            + "Proxy-Connection: keep-alive\r\nAccept-Encoding: gzip, br\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(body.utf8.count)\r\n\r\n\(body)")
        let reply = client.read(until: { String(decoding: $0, as: UTF8.self).hasSuffix("0\r\n\r\n") })
        h.captureRaw(reply)
        XCTAssertEqual(E2ERawClient.statusLine(reply), "HTTP/1.1 200 OK")
        let out = try XCTUnwrap(h.upstream.requests.first)
        for dropped in ["host", "connection", "x-hop-private", "keep-alive", "te", "proxy-authorization",
                        "proxy-connection", "accept-encoding", "content-length", "x-api-key"] {
            XCTAssertNil(out.headers[dropped], "\(dropped) must not be forwarded")
        }
        XCTAssertEqual(out.headers.values("authorization"), ["Bearer " + tokenA])
        XCTAssertEqual(out.body, Data(body.utf8))
    }

    func testClaudeAPIKeyAccountSendsTheKeyAndDropsTheClientsBearerAndOAuthBeta() async throws {
        let k = try h.account(.claude, .apiKey, "Claude Key", secret: claudeKey)
        use([k], [route("Key", [RouteTarget(accountID: k.id)])])
        h.upstream.enqueue(claudeStream())
        let r = try await messages()
        XCTAssertEqual(r.status, 200)
        let out = try XCTUnwrap(h.upstream.requests.first)
        XCTAssertEqual(out.headers["x-api-key"], claudeKey)
        XCTAssertNil(out.headers["authorization"], "the client's own token must not travel with the account key")
        XCTAssertEqual(out.headers["anthropic-beta"], "interleaved-thinking-2025-05-14,claude-code-20250219")
    }

    /// Claude Code logged in with an API key sends `x-api-key` and no OAuth beta. Routed to a
    /// subscription account, the request carries a bearer token, which Anthropic only accepts
    /// together with the `oauth-2025-04-20` beta; without it the reply is 401 and the gateway
    /// then marks a perfectly good subscription account as rejected.
    func testSubscriptionTokenIsSentWithTheOAuthBetaEvenWhenTheClientUsedAnAPIKey() async throws {
        let a = try h.account(.claude, .subscription, "Claude A", secret: tokenA)
        use([a], [route("Main", [RouteTarget(accountID: a.id)])])
        h.upstream.enqueue(claudeStream())
        var request = h.claudeCodeRequest(pane: pane, body: E2EBodies.messages())
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        request.setValue("sk-ant-api03-client-own-api-key", forHTTPHeaderField: "x-api-key")
        request.setValue("interleaved-thinking-2025-05-14,claude-code-20250219", forHTTPHeaderField: "anthropic-beta")
        let r = try await h.send(request)
        XCTAssertEqual(r.status, 200)
        let out = try XCTUnwrap(h.upstream.requests.first)
        XCTAssertEqual(out.headers.values("authorization"), ["Bearer " + tokenA])
        XCTAssertNil(out.headers["x-api-key"], "the client's own key is not sent with the account token")
        let betas = out.headers.values("anthropic-beta").flatMap { $0.split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let options = XCTExpectedFailure.Options()
        options.isStrict = false
        XCTExpectFailure("ClaudeAdapter.applyCredential(.claudeOAuth) never adds the oauth-2025-04-20 beta",
                         options: options) {
            XCTAssertTrue(betas.contains("oauth-2025-04-20"), "a bearer subscription token needs the OAuth beta")
        }
    }

    func testUnreachableVendorMovesToTheNextAccountWithoutRestingIt() async throws {
        let a = try h.account(.claude, .subscription, "Claude A", secret: tokenA)
        let b = try h.account(.claude, .subscription, "Claude B", secret: tokenB)
        use([a, b], [route("Main", [RouteTarget(accountID: a.id), RouteTarget(accountID: b.id)])])
        let tokenA = self.tokenA
        let answered = E2ELocked(0)
        // A's host cannot be reached (the transport throws); B answers.
        h.upstream.responder.value = { request in
            if request.headers["authorization"] == "Bearer " + tokenA { return nil }
            answered.mutate { $0 += 1 }
            return .sse(E2EBodies.anthropicStream())
        }
        let r = try await messages()
        XCTAssertEqual(r.status, 200)
        XCTAssertTrue(E2ESSE.isWellFormedMessage(r.body))
        XCTAssertEqual(h.upstream.requests.compactMap(bearer), [tokenA, tokenB])
        XCTAssertEqual(h.core.state, RouterState(), "a network failure says nothing about A's quota")
        XCTAssertEqual(h.events.routing, [served(b)])

        // When nothing is reachable the client gets a 502 in Anthropic's shape.
        h.upstream.responder.value = { _ in nil }
        let down = try await messages()
        XCTAssertEqual(down.status, 502)
        XCTAssertEqual(down.errorType, "api_error")
        XCTAssertEqual(answered.value, 1)
    }

    // MARK: 2. Failover inside one request

    func testPlanLimitFailsOverInsideTheRequestAndRestsTheAccountUntilItsReset() async throws {
        let a = try h.account(.claude, .subscription, "Claude A", secret: tokenA)
        let b = try h.account(.claude, .subscription, "Claude B", secret: tokenB)
        use([a, b], [route("Main", [RouteTarget(accountID: a.id), RouteTarget(accountID: b.id)])])
        let reset = start.addingTimeInterval(3600)
        let bReset = start.addingTimeInterval(18000)
        let usageHeaders = [("anthropic-ratelimit-unified-5h-utilization", "0.25"),
                            ("anthropic-ratelimit-unified-5h-reset", String(Int(bReset.timeIntervalSince1970)))]
        h.upstream.enqueue(planLimit(reset: reset), claudeStream(usageHeaders))

        let first = try await messages()
        XCTAssertEqual(first.status, 200)
        XCTAssertEqual(first.body, Data(E2EBodies.anthropicStream().joined().utf8), "only B's stream is seen")
        XCTAssertEqual(h.upstream.requests.compactMap(bearer), [tokenA, tokenB])
        XCTAssertEqual(h.upstream.requests[0].body, h.upstream.requests[1].body)
        let limited = RouterState(health: [a.id: AccountHealth(reason: .limited, until: reset)])
        let sample = AccountUsageSample(windows: [UsageWindow(label: "5h", utilization: 0.25, resetsAt: bReset)],
                                        at: start)
        let limitSample = AccountUsageSample(windows: [UsageWindow(label: "5h", utilization: 1, resetsAt: nil)],
                                             at: start)
        XCTAssertEqual(h.events.all, [
            .usage(account: a.id, sample: limitSample),
            .health(limited),
            .failedOver(pane: pane, from: a.id, to: b.id, reason: .limited),
            .usage(account: b.id, sample: sample),
            served(b),
        ])

        // A rests: the next request goes straight to B.
        h.events.clear()
        h.upstream.enqueue(claudeStream())
        let second = try await messages()
        XCTAssertEqual(second.status, 200)
        XCTAssertEqual(h.upstream.requests.compactMap(bearer), [tokenA, tokenB, tokenB])
        XCTAssertEqual(h.events.all, [served(b)])

        // Still resting one second before the reset.
        h.clock.advance(3599)
        h.upstream.enqueue(claudeStream())
        _ = try await messages()
        XCTAssertEqual(h.upstream.requests.last.flatMap(bearer), tokenB)

        // Past the reset A is first again.
        h.clock.advance(2)
        h.events.clear()
        h.upstream.enqueue(claudeStream())
        let fourth = try await messages()
        XCTAssertEqual(fourth.status, 200)
        XCTAssertEqual(h.upstream.requests.compactMap(bearer), [tokenA, tokenB, tokenB, tokenB, tokenA])
        XCTAssertEqual(h.events.all, [.health(RouterState()), served(a)])
        XCTAssertEqual(h.core.state, RouterState())
    }

    // MARK: 3. Every account limited

    func testExhaustedChainAnswers429WithRetryAfterAndSendsNothingWhileAllRest() async throws {
        let a = try h.account(.claude, .subscription, "Claude A", secret: tokenA)
        let b = try h.account(.claude, .subscription, "Claude B", secret: tokenB)
        use([a, b], [route("Main", [RouteTarget(accountID: a.id), RouteTarget(accountID: b.id)])])
        h.upstream.enqueue(planLimit(reset: start.addingTimeInterval(600)),
                           planLimit(reset: start.addingTimeInterval(1200)))

        let r = try await messages()
        XCTAssertEqual(r.status, 429)
        XCTAssertEqual(r.header("retry-after"), "600")
        XCTAssertEqual(r.header("content-type"), "application/json")
        let body = try JSONValue(data: r.body)
        XCTAssertEqual(body["type"]?.asString, "error")
        XCTAssertEqual(body["error"]?["type"]?.asString, "rate_limit_error")
        XCTAssertTrue(body["error"]?["message"]?.asString?.contains("Main") == true)
        XCTAssertEqual(h.upstream.count, 2)
        XCTAssertEqual(h.events.routing.filter { if case .usage = $0 { return false } else { return true } }, [
            .failedOver(pane: pane, from: a.id, to: b.id, reason: .limited),
            .failedOver(pane: pane, from: b.id, to: nil, reason: .limited),
        ])

        let retry = try await messages()
        XCTAssertEqual(retry.status, 429)
        XCTAssertEqual(retry.errorType, "rate_limit_error")
        XCTAssertEqual(retry.header("retry-after"), "600")
        XCTAssertEqual(h.upstream.count, 2, "nothing is sent while every account rests")

        h.clock.advance(100)
        let later = try await messages()
        XCTAssertEqual(later.header("retry-after"), "500")
        XCTAssertEqual(h.upstream.count, 2)
    }

    // MARK: 4. Throttles are relayed

    func testOrdinaryThrottleAndOverloadAreRelayedUnchangedWithoutFailoverOrCooldown() async throws {
        let a = try h.account(.claude, .subscription, "Claude A", secret: tokenA)
        let b = try h.account(.claude, .subscription, "Claude B", secret: tokenB)
        use([a, b], [route("Main", [RouteTarget(accountID: a.id), RouteTarget(accountID: b.id)])])
        let throttle = #"{"type":"error","error":{"type":"rate_limit_error","message":"Number of requests has "#
            + #"exceeded your rate limit."}}"#
        h.upstream.enqueue(.body(429, headers: [("content-type", "application/json"), ("retry-after", "10"),
                                                ("anthropic-ratelimit-requests-remaining", "0"),
                                                ("request-id", "req_throttle")], throttle))
        let r = try await messages()
        XCTAssertEqual(r.status, 429)
        XCTAssertEqual(r.text, throttle)
        XCTAssertEqual(r.header("retry-after"), "10")
        XCTAssertEqual(r.header("request-id"), "req_throttle")

        let overloaded = #"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#
        h.upstream.enqueue(.body(529, headers: [("content-type", "application/json")], overloaded))
        let o = try await messages()
        XCTAssertEqual(o.status, 529)
        XCTAssertEqual(o.text, overloaded)

        XCTAssertEqual(h.upstream.requests.compactMap(bearer), [tokenA, tokenA], "B is never tried")
        XCTAssertEqual(h.core.state, RouterState())
        XCTAssertTrue(h.events.all.isEmpty)
    }

    // MARK: 5. Rejected token

    func testRejectedTokenMarksTheAccountUnauthorizedUntilHealthIsCleared() async throws {
        let a = try h.account(.claude, .subscription, "Claude A", secret: tokenA)
        let b = try h.account(.claude, .subscription, "Claude B", secret: tokenB)
        use([a, b], [route("Main", [RouteTarget(accountID: a.id), RouteTarget(accountID: b.id)])])
        h.upstream.enqueue(.body(401, headers: [("content-type", "application/json")],
                                 #"{"type":"error","error":{"type":"authentication_error","#
                                    + #""message":"OAuth token has expired."}}"#),
                           claudeStream())
        let r = try await messages()
        XCTAssertEqual(r.status, 200)
        XCTAssertTrue(E2ESSE.isWellFormedMessage(r.body))
        XCTAssertEqual(h.upstream.requests.compactMap(bearer), [tokenA, tokenB],
                       "a pasted token cannot be refreshed, so A is asked once")
        XCTAssertEqual(h.core.state, RouterState(health: [a.id: AccountHealth(reason: .unauthorized, until: nil)]))
        XCTAssertEqual(h.events.routing, [.failedOver(pane: pane, from: a.id, to: b.id, reason: .unauthorized),
                                          served(b)])

        h.clock.advance(30 * 86400)
        h.upstream.enqueue(claudeStream())
        _ = try await messages()
        XCTAssertEqual(h.upstream.requests.last.flatMap(bearer), tokenB, "a rejected login has no expiry")

        h.core.clearHealth(account: a.id)
        h.upstream.enqueue(claudeStream())
        _ = try await messages()
        XCTAssertEqual(h.upstream.requests.compactMap(bearer), [tokenA, tokenB, tokenB, tokenA])
    }

    // MARK: 6. Live configuration

    func testSnapshotChangesApplyToTheNextRequestOnTheSameConnection() async throws {
        let a = try h.account(.claude, .subscription, "Claude A", secret: tokenA)
        let b = try h.account(.claude, .subscription, "Claude B", secret: tokenB)
        let ra = route("A first", [RouteTarget(accountID: a.id)])
        let rb = route("B first", [RouteTarget(accountID: b.id)])
        use([a, b], [ra, rb], default: .route(ra.id))
        for _ in 0..<4 { h.upstream.enqueue(claudeStream()) }

        let r1 = try await messages()
        h.config.update { $0.routing.setDefault(.route(rb.id)) }
        let r2 = try await messages()
        h.config.update { $0.paneOverrides[pane] = .route(ra.id) }
        let r3 = try await messages()
        h.config.update { $0.paneOverrides[pane] = .direct }
        let r4 = try await messages()

        XCTAssertEqual([r1, r2, r3, r4].map(\.status), [200, 200, 200, 200])
        XCTAssertEqual(h.upstream.requests.compactMap(bearer), [tokenA, tokenB, tokenA, E2EHarness.clientToken])
        let direct = try XCTUnwrap(h.upstream.requests.last)
        XCTAssertEqual(direct.url.absoluteString, "https://api.anthropic.com/v1/messages?beta=true")
        XCTAssertEqual(direct.headers["anthropic-beta"], E2EBodies.betas, "Direct leaves every header as sent")
        XCTAssertEqual(h.server.acceptedCount, 1, "all four requests used one keep-alive connection")
        XCTAssertEqual(h.events.routing, [served(a), served(b), served(a)], "Direct reports nothing")
    }

    // MARK: 7. Cross-vendor chain

    private struct Chain {
        var claude: Account
        var openAI: Account
        var gemini: Account
        var toolUseID: String
    }

    /// Claude (limited) -> OpenAI (served), then OpenAI (out of quota) -> Gemini (calls a tool).
    private func runCrossVendorChain() async throws -> Chain {
        let c = try h.account(.claude, .subscription, "Claude", secret: tokenA)
        let o = try h.account(.openai, .apiKey, "OpenAI", secret: openAIKey)
        let g = try h.account(.gemini, .apiKey, "Gemini", secret: geminiKey)
        use([c, o, g], [route("Everything", [
            RouteTarget(accountID: c.id),
            RouteTarget(accountID: o.id, model: .named("gpt-5"), smallModel: "gpt-5-mini"),
            RouteTarget(accountID: g.id, model: .named("gemini-2.5-pro")),
        ])])

        // Claude is at its limit; OpenAI serves.
        h.upstream.enqueue(planLimit(reset: start.addingTimeInterval(3600)), .sse(E2EBodies.openAIStream()))
        let first = try await messages()
        XCTAssertEqual(first.status, 200)
        XCTAssertEqual(first.header("content-type"), "text/event-stream")
        let events = E2ESSE.events(first.body).map(\.json)
        XCTAssertEqual(events.compactMap { $0["type"]?.asString }, [
            "message_start", "content_block_start", "content_block_delta", "content_block_delta",
            "content_block_stop", "message_delta", "message_stop",
        ])
        XCTAssertEqual(events.first?["message"]?["model"]?.asString, "gpt-5")
        XCTAssertEqual(events[1]["content_block"]?["type"]?.asString, "text")
        XCTAssertEqual(events[2...3].compactMap { $0["delta"]?["text"]?.asString }, ["Here are ", "the files."])
        XCTAssertEqual(events[5]["delta"]?["stop_reason"]?.asString, "end_turn")
        XCTAssertEqual(events[5]["usage"]?["output_tokens"]?.asInt, 42)
        XCTAssertEqual(events[5]["usage"]?["input_tokens"]?.asInt, 200)
        XCTAssertEqual(events[5]["usage"]?["cache_read_input_tokens"]?.asInt, 1000)
        XCTAssertTrue(E2ESSE.isWellFormedMessage(first.body))

        let openAI = try XCTUnwrap(h.upstream.requests.last)
        XCTAssertEqual(openAI.url.absoluteString, "https://api.openai.com/v1/responses")
        XCTAssertEqual(openAI.headers.values("authorization"), ["Bearer " + openAIKey])
        XCTAssertNil(openAI.headers["anthropic-beta"])
        XCTAssertNil(openAI.headers["x-app"])
        XCTAssertFalse(String(decoding: openAI.body, as: UTF8.self).contains(E2EHarness.clientToken))
        let request = try json(openAI)
        XCTAssertEqual(request["model"]?.asString, "gpt-5")
        XCTAssertEqual(request["stream"]?.asBool, true)
        XCTAssertEqual(request["store"]?.asBool, false)
        XCTAssertTrue(request["instructions"]?.asString?.hasPrefix("You are Claude Code") == true)
        XCTAssertEqual(request["input"]?[0]?["role"]?.asString, "user")
        XCTAssertEqual(request["input"]?[0]?["content"]?[0]?["text"]?.asString, "List the files in this directory.")
        XCTAssertEqual(request["tools"]?.asArray?.compactMap { $0["name"]?.asString }, ["Bash", "Read"])
        XCTAssertNotNil(request["prompt_cache_key"]?.asString)
        XCTAssertEqual(h.events.routing.last, served(o, model: "gpt-5"))

        // OpenAI is out of quota; Gemini serves and calls a tool.
        h.upstream.enqueue(.body(429, headers: [("content-type", "application/json")],
                                 #"{"error":{"message":"You exceeded your current quota, please check your plan "#
                                    + #"and billing details.","type":"insufficient_quota","param":null,"#
                                    + #""code":"insufficient_quota"}}"#),
                           .sse(E2EBodies.geminiFunctionCallStream(signature: geminiSignature)))
        let second = try await messages()
        XCTAssertEqual(second.status, 200)
        XCTAssertEqual(h.upstream.count, 4, "Claude still rests, so only OpenAI and Gemini are asked")
        let gemini = try XCTUnwrap(h.upstream.requests.last)
        XCTAssertEqual(gemini.url.absoluteString,
                       "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse")
        XCTAssertEqual(gemini.headers["x-goog-api-key"], geminiKey)
        XCTAssertNil(gemini.headers["authorization"])
        let geminiBody = try json(gemini)
        XCTAssertEqual(geminiBody["tools"]?[0]?["functionDeclarations"]?.asArray?.compactMap { $0["name"]?.asString },
                       ["Bash", "Read"])
        XCTAssertEqual(geminiBody["contents"]?[0]?["role"]?.asString, "user")

        let tool = E2ESSE.events(second.body).map(\.json)
        XCTAssertTrue(E2ESSE.isWellFormedMessage(second.body))
        let toolStart = try XCTUnwrap(tool.first { $0["content_block"]?["type"]?.asString == "tool_use" })
        XCTAssertEqual(toolStart["content_block"]?["name"]?.asString, "Bash")
        let id = try XCTUnwrap(toolStart["content_block"]?["id"]?.asString)
        XCTAssertTrue(id.hasPrefix("toolu_"))
        let partials = tool.filter { $0["delta"]?["type"]?.asString == "input_json_delta" }
            .compactMap { $0["delta"]?["partial_json"]?.asString }
        XCTAssertFalse(partials.isEmpty)
        XCTAssertEqual(try JSONValue(parsing: partials.joined())["command"]?.asString, "ls -la")
        XCTAssertEqual(tool.first { $0["type"]?.asString == "message_delta" }?["delta"]?["stop_reason"]?.asString,
                       "tool_use")
        XCTAssertEqual(h.events.routing.suffix(2), [
            .failedOver(pane: pane, from: o.id, to: g.id, reason: .limited),
            served(g, model: "gemini-2.5-pro"),
        ])
        XCTAssertEqual(h.core.state.health[o.id], AccountHealth(reason: .limited,
                                                                until: self.start.addingTimeInterval(Router.defaultCooldown)))
        return Chain(claude: c, openAI: o, gemini: g, toolUseID: id)
    }

    func testCrossVendorChainTranslatesOpenAIAndGeminiRepliesIntoAnthropicStreams() async throws {
        _ = try await runCrossVendorChain()
    }

    // MARK: 8. Tool results through translated vendors

    private func toolRoundTrip(_ id: String) -> Data {
        E2EBodies.messages([
            E2EBodies.firstUserTurn,
            ["role": "assistant", "content": [
                ["type": "tool_use", "id": "toolu_01EarlierReadCall", "name": "Read", "input": ["file_path": "README.md"]],
            ]],
            ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "toolu_01EarlierReadCall", "content": "# Readme"],
            ]],
            ["role": "assistant", "content": [
                ["type": "text", "text": "I'll list the files."],
                ["type": "tool_use", "id": .string(id), "name": "Bash", "input": ["command": "ls -la"]],
            ]],
            ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": .string(id), "content": [["type": "text", "text": "a.txt\nb.txt"]]],
            ]],
        ])
    }

    func testToolResultsRoundTripThroughGeminiAndOpenAI() async throws {
        let chain = try await runCrossVendorChain()
        let body = toolRoundTrip(chain.toolUseID)

        // Gemini (Claude and OpenAI still rest).
        h.upstream.enqueue(.sse(E2EBodies.geminiTextStream("Two files.")))
        let viaGemini = try await messages(nil, body)
        XCTAssertEqual(viaGemini.status, 200)
        XCTAssertTrue(E2ESSE.isWellFormedMessage(viaGemini.body))
        let gemini = try json(try XCTUnwrap(h.upstream.requests.last))
        let contents = try XCTUnwrap(gemini["contents"]?.asArray)
        XCTAssertEqual(contents.compactMap { $0["role"]?.asString }, ["user", "model", "user", "model", "user"])
        let earlierCall = contents[1]["parts"]?[0]
        XCTAssertEqual(earlierCall?["functionCall"]?["name"]?.asString, "Read")
        XCTAssertEqual(earlierCall?["functionCall"]?["id"]?.asString, "toolu_01EarlierReadCall")
        XCTAssertEqual(earlierCall?["thoughtSignature"]?.asString, GeminiThoughtSignature.skipValidator,
                       "a call Gemini never signed gets the documented sentinel")
        XCTAssertEqual(contents[2]["parts"]?[0]?["functionResponse"]?["id"]?.asString, "toolu_01EarlierReadCall")
        XCTAssertEqual(contents[2]["parts"]?[0]?["functionResponse"]?["response"]?["output"]?.asString, "# Readme")
        let parts = try XCTUnwrap(contents[3]["parts"]?.asArray)
        XCTAssertEqual(parts.first?["text"]?.asString, "I'll list the files.")
        let call = try XCTUnwrap(parts.first { $0["functionCall"] != nil })
        XCTAssertEqual(call["functionCall"]?["name"]?.asString, "Bash")
        XCTAssertEqual(call["functionCall"]?["id"]?.asString, chain.toolUseID)
        XCTAssertEqual(call["functionCall"]?["args"]?["command"]?.asString, "ls -la")
        XCTAssertEqual(call["thoughtSignature"]?.asString, geminiSignature,
                       "the signature Gemini sent with the call goes back on it")
        let response = contents[4]["parts"]?[0]?["functionResponse"]
        XCTAssertEqual(response?["name"]?.asString, "Bash")
        XCTAssertEqual(response?["id"]?.asString, chain.toolUseID)
        XCTAssertEqual(response?["response"]?["output"]?.asString, "a.txt\nb.txt")

        // OpenAI, once its rest is cleared.
        h.core.clearHealth(account: chain.openAI.id)
        h.upstream.enqueue(.sse(E2EBodies.openAIStream(["Done."])))
        let viaOpenAI = try await messages(nil, body)
        XCTAssertEqual(viaOpenAI.status, 200)
        let openAI = try XCTUnwrap(h.upstream.requests.last)
        XCTAssertEqual(openAI.url.host, "api.openai.com")
        let input = try XCTUnwrap(try json(openAI)["input"]?.asArray)
        let calls = input.filter { $0["type"]?.asString == "function_call" }
        let outputs = input.filter { $0["type"]?.asString == "function_call_output" }
        XCTAssertEqual(calls.compactMap { $0["call_id"]?.asString }, ["toolu_01EarlierReadCall", chain.toolUseID])
        XCTAssertEqual(calls.compactMap { $0["name"]?.asString }, ["Read", "Bash"])
        XCTAssertEqual(try JSONValue(parsing: calls[1]["arguments"]?.asString ?? "")["command"]?.asString, "ls -la")
        XCTAssertEqual(outputs.compactMap { $0["call_id"]?.asString }, ["toolu_01EarlierReadCall", chain.toolUseID])
        XCTAssertEqual(outputs.compactMap { $0["output"]?.asString }, ["# Readme", "a.txt\nb.txt"])
        let callIndex = try XCTUnwrap(input.firstIndex { $0["call_id"]?.asString == chain.toolUseID })
        let outputIndex = try XCTUnwrap(input.lastIndex { $0["call_id"]?.asString == chain.toolUseID })
        XCTAssertLessThan(callIndex, outputIndex, "each output follows its call")
    }

    // MARK: 9. Failing back to Claude

    func testFailingBackToClaudeAfterATranslatedTurnDropsForeignThinkingBlocks() async throws {
        let c = try h.account(.claude, .subscription, "Claude", secret: tokenA)
        use([c], [route("Claude", [RouteTarget(accountID: c.id)])])
        let openAISignature = "mgr1.openai." + OpenAIReasoningSignature.base64URL(
            Data(#"{"b":"api","id":"rs_e2e1","ec":"gAAAAABe2eEncryptedReasoning"}"#.utf8))
        let geminiThought = try XCTUnwrap(GeminiThoughtSignature.encode(geminiSignature, backend: .apiKey))
        let body = E2EBodies.messages([
            E2EBodies.firstUserTurn,
            ["role": "assistant", "content": [
                ["type": "thinking", "thinking": "Listing is quickest.", "signature": .string(openAISignature)],
                ["type": "text", "text": "I'll list the files."],
                ["type": "tool_use", "id": "call_e2eOpenAI1", "name": "Bash", "input": ["command": "ls"]],
            ]],
            ["role": "user", "content": [["type": "tool_result", "tool_use_id": "call_e2eOpenAI1", "content": "a.txt"]]],
            ["role": "assistant", "content": [
                ["type": "thinking", "thinking": "", "signature": .string(geminiThought)],
                ["type": "text", "text": "One file."],
            ]],
            ["role": "user", "content": "Thanks. Now from Claude."],
        ])
        h.upstream.enqueue(claudeStream())
        let r = try await messages(nil, body)
        XCTAssertEqual(r.status, 200)
        let out = try XCTUnwrap(h.upstream.requests.first)
        XCTAssertEqual(bearer(out), tokenA)
        let forwarded = String(decoding: out.body, as: UTF8.self)
        XCTAssertTrue(forwarded.contains("call_e2eOpenAI1"), "tool history survives the switch")
        XCTAssertTrue(forwarded.contains("I'll list the files."))
        let options = XCTExpectedFailure.Options()
        options.isStrict = false
        XCTExpectFailure("Claude adapter forwards OpenAI-signed thinking blocks, which Anthropic rejects",
                         options: options) {
            XCTAssertFalse(forwarded.contains("mgr1.openai."), "OpenAI-signed thinking must not reach Anthropic")
        }
        XCTExpectFailure("Claude adapter forwards Gemini-signed thinking blocks, which Anthropic rejects",
                         options: options) {
            XCTAssertFalse(forwarded.contains("mgr1.gemini."), "Gemini-signed thinking must not reach Anthropic")
        }
    }

    // MARK: 10. Non-streaming

    func testNonStreamingRequestServedByOpenAIGetsOneJSONMessage() async throws {
        let o = try h.account(.openai, .apiKey, "OpenAI", secret: openAIKey)
        use([o], [route("OpenAI", [RouteTarget(accountID: o.id, model: .named("gpt-5"))])])
        h.upstream.enqueue(.sse(E2EBodies.openAIStream()))
        let r = try await messages(nil, E2EBodies.messages(stream: false))
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(r.header("content-type"), "application/json")
        let message = try JSONValue(data: r.body)
        XCTAssertEqual(message["type"]?.asString, "message")
        XCTAssertEqual(message["role"]?.asString, "assistant")
        XCTAssertEqual(message["model"]?.asString, "gpt-5")
        XCTAssertEqual(message["content"]?.asArray?.count, 1)
        XCTAssertEqual(message["content"]?[0]?["type"]?.asString, "text")
        XCTAssertEqual(message["content"]?[0]?["text"]?.asString, "Here are the files.")
        XCTAssertEqual(message["stop_reason"]?.asString, "end_turn")
        XCTAssertEqual(message["usage"]?["output_tokens"]?.asInt, 42)
        XCTAssertEqual(try json(try XCTUnwrap(h.upstream.requests.first))["stream"]?.asBool, true,
                       "OpenAI is always read as a stream")
    }

    func testUpstreamThatBreaksOffMidStreamEndsInAnAnthropicError() async throws {
        let o = try h.account(.openai, .apiKey, "OpenAI", secret: openAIKey)
        use([o], [route("OpenAI", [RouteTarget(accountID: o.id, model: .named("gpt-5"))])])
        let partial = E2EBodies.openAIStream().prefix(4).map { E2EReply.Step.chunk(Data($0.utf8)) }

        // Streaming: the head is already out, so an `error` event ends the stream.
        h.upstream.enqueue(E2EReply(200, headers: [("content-type", "text/event-stream")], steps: partial + [.fail]))
        let streamed = try await messages()
        XCTAssertEqual(streamed.status, 200)
        let types = E2ESSE.types(streamed.body)
        XCTAssertEqual(types.first, "message_start")
        XCTAssertEqual(types.last, "error")
        XCTAssertFalse(types.contains("message_stop"))

        // Not streaming: nothing has been sent yet, so the status itself should say it failed.
        h.upstream.enqueue(E2EReply(200, headers: [("content-type", "text/event-stream")], steps: partial + [.fail]))
        let single = try await messages(nil, E2EBodies.messages(stream: false))
        XCTAssertEqual(single.errorType, "api_error")
        let options = XCTExpectedFailure.Options()
        options.isStrict = false
        XCTExpectFailure("Non-streaming transcoded replies send 200 before the upstream body is read",
                         options: options) {
            XCTAssertFalse((200..<300).contains(single.status), "a failed reply must not be 200 with an error body")
        }
    }

    // MARK: 11. Admission

    func testAdmissionRejectsStrangersWithoutAnyUpstreamRequest() async throws {
        let a = try h.account(.claude, .subscription, "Claude A", secret: tokenA)
        use([a], [route("Main", [RouteTarget(accountID: a.id)])])
        let prefix = h.prefix(pane)
        let secret = try XCTUnwrap(h.serverSecret)
        let wrong = String(secret.dropLast()) + (secret.hasSuffix("A") ? "B" : "A")
        let host = "Host: 127.0.0.1:\(h.port)\r\n"
        let tail = "Authorization: Bearer \(E2EHarness.clientToken)\r\nContent-Length: 0\r\n\r\n"
        let cases: [(String, String, String)] = [
            ("wrong secret", "POST /p/\(pane.uuidString)/\(wrong)/v1/messages HTTP/1.1\r\n\(host)\(tail)", "404"),
            ("missing prefix", "POST /v1/messages HTTP/1.1\r\n\(host)\(tail)", "404"),
            ("secret without pane", "POST /p/\(secret)/v1/messages HTTP/1.1\r\n\(host)\(tail)", "404"),
            ("origin", "POST \(prefix)/v1/messages HTTP/1.1\r\n\(host)Origin: https://evil.example\r\n\(tail)", "403"),
            ("bad host", "POST \(prefix)/v1/messages HTTP/1.1\r\nHost: evil.example:\(h.port)\r\n\(tail)", "400"),
            ("oversized head", "POST \(prefix)/v1/messages HTTP/1.1\r\n\(host)X-Pad: "
                + String(repeating: "a", count: HTTPRequestParser.maxHeadBytes + 64), "431"),
        ]
        for (name, wire, status) in cases {
            let client = try E2ERawClient(port: h.port)
            client.send(wire)
            let reply = client.read()
            h.captureRaw(reply)
            XCTAssertTrue(E2ERawClient.statusLine(reply).hasPrefix("HTTP/1.1 \(status)"),
                          "\(name): \(E2ERawClient.statusLine(reply))")
        }
        XCTAssertEqual(h.upstream.count, 0)

        var hello = URLRequest(url: URL(string: h.baseURL(pane) + "/api/hello")!)
        hello.httpMethod = "HEAD"
        let probe = try await h.send(hello)
        XCTAssertEqual(probe.status, 200)
        XCTAssertTrue(probe.body.isEmpty)
        XCTAssertEqual(h.upstream.count, 0)
        XCTAssertTrue(h.events.all.isEmpty)
    }

    func testAnotherPanesUUIDWithTheLaunchSecretSelectsThatPanesRoute() async throws {
        let a = try h.account(.claude, .subscription, "Claude A", secret: tokenA)
        let b = try h.account(.claude, .subscription, "Claude B", secret: tokenB)
        let ra = route("A", [RouteTarget(accountID: a.id)])
        let rb = route("B", [RouteTarget(accountID: b.id)])
        let other = UUID()
        use([a, b], [ra, rb], default: .route(ra.id), overrides: [other: .route(rb.id)])
        h.upstream.enqueue(claudeStream())
        // The URL handed to this pane, with only the pane UUID swapped.
        let swapped = h.baseURL(pane).replacingOccurrences(of: pane.uuidString.uppercased(),
                                                           with: other.uuidString.uppercased())
        var request = h.claudeCodeRequest(pane: pane, body: E2EBodies.messages())
        request.url = URL(string: swapped + "/v1/messages?beta=true")
        let r = try await h.send(request)
        XCTAssertEqual(r.status, 200)
        XCTAssertEqual(h.upstream.requests.compactMap(bearer), [tokenB])
        XCTAssertEqual(h.events.routing, [.served(pane: other, account: b.id, model: E2EHarness.claudeModel)])
    }

    func testCountTokensIsRelayedOnAClaudeRouteAndEstimatedOnAnOpenAIRoute() async throws {
        let a = try h.account(.claude, .subscription, "Claude A", secret: tokenA)
        let o = try h.account(.openai, .apiKey, "OpenAI", secret: openAIKey)
        let rc = route("Claude", [RouteTarget(accountID: a.id), RouteTarget(accountID: o.id, model: .named("gpt-5"))])
        let ro = route("OpenAI", [RouteTarget(accountID: o.id, model: .named("gpt-5")), RouteTarget(accountID: a.id)])
        let openAIPane = UUID()
        use([a, o], [rc, ro], default: .route(rc.id), overrides: [openAIPane: .route(ro.id)])
        let body = E2EBodies.messages()

        h.upstream.enqueue(.body(200, headers: [("content-type", "application/json")], #"{"input_tokens":4321}"#))
        let relayed = try await h.send(h.claudeCodeRequest(pane: pane, body: body, path: "/v1/messages/count_tokens"))
        XCTAssertEqual(relayed.status, 200)
        XCTAssertEqual(relayed.text, #"{"input_tokens":4321}"#)
        let out = try XCTUnwrap(h.upstream.requests.first)
        XCTAssertEqual(out.url.absoluteString, "https://api.anthropic.com/v1/messages/count_tokens?beta=true")
        XCTAssertEqual(bearer(out), tokenA)
        XCTAssertEqual(out.body, body)

        let estimated = try await h.send(h.claudeCodeRequest(pane: openAIPane, body: body,
                                                            path: "/v1/messages/count_tokens"))
        XCTAssertEqual(estimated.status, 200)
        XCTAssertEqual(try JSONValue(data: estimated.body)["input_tokens"]?.asInt, body.count / 4)
        XCTAssertEqual(h.upstream.count, 1, "the estimate needs no upstream")
    }

    // MARK: 12. Client disconnect

    func testClientDisconnectMidStreamCancelsTheUpstreamRequest() async throws {
        let a = try h.account(.claude, .subscription, "Claude A", secret: tokenA)
        use([a], [route("Main", [RouteTarget(accountID: a.id)])])
        let chunks = E2EBodies.anthropicStream()
        h.upstream.enqueue(E2EReply(200, headers: [("content-type", "text/event-stream")],
                                    steps: [.chunk(Data(chunks[0].utf8)), .hold]))
        let body = String(decoding: E2EBodies.messages(), as: UTF8.self)
        let client = try E2ERawClient(port: h.port)
        client.send("POST \(h.prefix(pane))/v1/messages?beta=true HTTP/1.1\r\nHost: 127.0.0.1:\(h.port)\r\n"
            + "Authorization: Bearer \(E2EHarness.clientToken)\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(body.utf8.count)\r\n\r\n\(body)")
        let head = client.read(until: { String(decoding: $0, as: UTF8.self).contains("message_start") })
        h.captureRaw(head)
        XCTAssertTrue(String(decoding: head, as: UTF8.self).contains("message_start"))
        XCTAssertNil(h.upstream.endings[0], "upstream is still streaming")
        client.close()

        let cancelled = await h.waitUntil { self.h.upstream.endings[0] == .cancelled }
        XCTAssertTrue(cancelled, "closing the client cancels the upstream body")
        let closed = await h.waitUntil { self.h.server.openConnectionCount == 0 }
        XCTAssertTrue(closed)
        XCTAssertEqual(h.upstream.count, 1)
    }

    // MARK: 13. Concurrency

    func testConcurrentRequestsAcrossPanesWhileTheSnapshotChurnsAndAnAccountHitsItsLimit() async throws {
        h.shutdown()
        h = try E2EHarness(maxConnectionsPerHost: 16)
        let c1 = try h.account(.claude, .subscription, "C1", secret: tokenA)
        let c2 = try h.account(.claude, .subscription, "C2", secret: tokenB)
        let c3 = try h.account(.claude, .apiKey, "C3", secret: claudeKey)
        let o = try h.account(.openai, .apiKey, "O", secret: openAIKey)
        let accounts = [c1, c2, c3, o]
        let routes = [
            route("R1", [RouteTarget(accountID: c1.id), RouteTarget(accountID: c2.id)]),
            route("R2", [RouteTarget(accountID: c2.id), RouteTarget(accountID: c3.id)]),
            route("R3", [RouteTarget(accountID: o.id, model: .named("gpt-5")), RouteTarget(accountID: c3.id)]),
            route("R4", [RouteTarget(accountID: c3.id), RouteTarget(accountID: c1.id)]),
        ]
        let panes = (0..<4).map { _ in UUID() }
        let variants = (0..<2).map { v in
            h.snapshot(accounts: accounts, routes: routes, default: .route(routes[v].id),
                       overrides: Dictionary(uniqueKeysWithValues: panes.enumerated().map { n, p in
                           (p, RouteSelection.route(routes[(n + v * 3) % 4].id))
                       }))
        }
        h.config.set(variants[0])

        let reset = start.addingTimeInterval(3600)
        let flipped = E2ELocked(false)
        let c1Limits = E2ELocked(0)
        let tokenA = self.tokenA, tokenB = self.tokenB, claudeKey = self.claudeKey
        let pace: [E2EReply.Step] = E2EBodies.anthropicStream().flatMap { [.chunk(Data($0.utf8)), .pause(0.001)] }
        h.upstream.responder.value = { request in
            if request.url.host == "api.openai.com" { return .sse(E2EBodies.openAIStream()) }
            let auth = request.headers["authorization"]
            if auth == "Bearer " + tokenA, flipped.value {
                c1Limits.mutate { $0 += 1 }
                return .body(429, headers: E2EBodies.planLimitHeaders(reset: reset), E2EBodies.anthropicRateLimitBody)
            }
            guard auth == "Bearer " + tokenA || auth == "Bearer " + tokenB || request.headers["x-api-key"] == claudeKey
            else { return .body(500, "unexpected credential") }
            return E2EReply(200, headers: [("content-type", "text/event-stream")], steps: pace)
        }

        let failures = E2ELocked<[String]>([])
        let completed = E2ELocked(0)
        let stop = E2ELocked(false)
        let harness = h!
        let done = expectation(description: "all requests completed")
        Task {
            let churn = Task {
                var n = 0
                while !stop.value {
                    harness.config.set(variants[n % 2])
                    n += 1
                    try? await Task.sleep(nanoseconds: 300_000)
                }
            }
            await withTaskGroup(of: Void.self) { group in
                for i in 0..<40 {
                    group.addTask {
                        let pane = panes[i % 4]
                        do {
                            let r = try await harness.send(harness.claudeCodeRequest(pane: pane, body: E2EBodies.messages()))
                            if r.status != 200 || !E2ESSE.isWellFormedMessage(r.body) {
                                failures.mutate { $0.append("request \(i): \(r.status) \(r.text.prefix(200))") }
                            }
                        } catch {
                            failures.mutate { $0.append("request \(i): \(error)") }
                        }
                        if completed.mutate({ $0 += 1; return $0 }) == 20 { flipped.value = true }
                    }
                }
            }
            stop.value = true
            await churn.value
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 30)

        XCTAssertEqual(failures.value, [])
        XCTAssertEqual(completed.value, 40)
        let served = harness.events.all.filter { if case .served = $0 { return true } else { return false } }
        XCTAssertEqual(served.count, 40, "every request was served by exactly one account")
        let state = harness.core.state
        XCTAssertTrue(Set(state.health.keys).isSubset(of: [c1.id]), "only C1 was ever limited: \(state)")
        if let health = state.health[c1.id] {
            XCTAssertEqual(health, AccountHealth(reason: .limited, until: reset))
        }
        if c1Limits.value == 0 { XCTAssertEqual(state, RouterState()) }
        XCTAssertEqual(harness.events.lastHealth ?? RouterState(), state, "the last reported health is the current one")
        let open = await harness.waitUntil { harness.upstream.endings.count == harness.upstream.count }
        XCTAssertTrue(open, "every upstream body was consumed or released")
    }

    // MARK: 14. Secrets hygiene

    func testFailureRepliesNeverEchoAccountSecretsOrTheServerSecret() async throws {
        let c = try h.account(.claude, .subscription, "Claude", secret: tokenA)
        let o = try h.account(.openai, .apiKey, "OpenAI", secret: openAIKey)
        let g = try h.account(.gemini, .apiKey, "Gemini", secret: geminiKey)
        let gs = try h.account(.gemini, .subscription, "Gemini login")
        let oc = try h.account(.openai, .subscription, "ChatGPT")
        let ro = route("O", [RouteTarget(accountID: o.id, model: .named("gpt-5"))])
        let rg = route("G", [RouteTarget(accountID: g.id, model: .named("gemini-2.5-pro"))])
        let rgs = route("GS", [RouteTarget(accountID: gs.id, model: .named("gemini-2.5-pro"))])
        let roc = route("OC", [RouteTarget(accountID: oc.id, model: .named("gpt-5"))])
        let rc = route("C", [RouteTarget(accountID: c.id), RouteTarget(accountID: o.id, model: .named("gpt-5"))])
        let panes = (0..<5).map { _ in UUID() }
        use([c, o, g, gs, oc], [ro, rg, rgs, roc, rc], overrides: [
            panes[0]: .route(ro.id), panes[1]: .route(rg.id), panes[2]: .route(rgs.id), panes[3]: .route(roc.id),
            panes[4]: .route(rc.id),
        ])

        // OpenAI echoes the key in a 400.
        h.upstream.enqueue(.body(400, headers: [("content-type", "application/json")],
                                 #"{"error":{"message":"Invalid request for key \#(openAIKey) (\#(openAIKey))","#
                                    + #""type":"invalid_request_error","param":null,"code":null}}"#))
        let o400 = try await messages(panes[0])
        XCTAssertEqual(o400.status, 400)
        XCTAssertEqual(o400.errorType, "invalid_request_error")

        // OpenAI fails inside the stream with the key in the message.
        h.upstream.enqueue(.sse([
            "data: {\"type\":\"response.created\",\"response\":{\"id\":\"r\"}}\n\n",
            "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"server_error\","
                + "\"message\":\"Bearer \(openAIKey) failed\"}}}\n\n",
        ]))
        let oStream = try await messages(panes[0])
        XCTAssertEqual(E2ESSE.types(oStream.body).last, "error")

        // Gemini echoes the API key in a 400.
        h.upstream.enqueue(.body(400, headers: [("content-type", "application/json")],
                                 #"{"error":{"code":400,"message":"Bad request for key=\#(geminiKey)","#
                                    + #""status":"INVALID_ARGUMENT"}}"#))
        let g400 = try await messages(panes[1])
        XCTAssertEqual(g400.status, 400)

        // Gemini (Google login) reports an error event carrying the access token.
        h.upstream.enqueue(.sse([
            "data: {\"error\":{\"code\":500,\"message\":\"internal: Authorization: Bearer \(E2EHarness.googleToken)\","
                + "\"status\":\"INTERNAL\"}}\r\n\r\n",
        ]))
        let gsStream = try await messages(panes[2])
        XCTAssertEqual(E2ESSE.types(gsStream.body).last, "error")
        let codeAssist = try XCTUnwrap(h.upstream.requests.last)
        XCTAssertEqual(codeAssist.url.host, GeminiAdapter.codeAssistHost)
        XCTAssertEqual(codeAssist.headers["authorization"], "Bearer " + E2EHarness.googleToken)

        // ChatGPT login: a usage limit with the token in the message, then the exhausted reply.
        h.upstream.enqueue(.body(429, headers: [("content-type", "application/json")],
                                 #"{"error":{"type":"usage_limit_reached","message":"limit for "#
                                    + #"\#(E2EHarness.chatGPTToken)","resets_in_seconds":600}}"#))
        let chatGPT = try await messages(panes[3])
        XCTAssertEqual(chatGPT.status, 429)
        XCTAssertEqual(h.upstream.requests.last?.url.host, "chatgpt.com")
        XCTAssertEqual(h.upstream.requests.last?.headers["chatgpt-account-id"], "acct-e2e")

        // Claude rejects its token, OpenAI is out of quota: the chain is exhausted.
        h.upstream.enqueue(.body(401, headers: [("content-type", "application/json")],
                                 #"{"type":"error","error":{"type":"authentication_error","message":"invalid"}}"#),
                           .body(429, headers: [("content-type", "application/json")],
                                 #"{"error":{"code":"insufficient_quota","message":"quota for \#(openAIKey)"}}"#))
        let exhausted = try await messages(panes[4])
        XCTAssertEqual(exhausted.status, 429)
        XCTAssertNotNil(exhausted.header("retry-after"))

        // No vendor ever received another vendor's secret, or the client's own token.
        for request in h.upstream.requests {
            let wire = request.headers.fields.map { $0.name + ": " + $0.value }.joined(separator: "\n")
                + String(decoding: request.body, as: UTF8.self)
            XCTAssertFalse(wire.contains(E2EHarness.clientToken), "\(request.url.host ?? "")")
            XCTAssertFalse(wire.contains(h.serverSecret ?? "-"))
            if request.url.host != ClaudeAdapter.host { XCTAssertFalse(wire.contains(tokenA)) }
            if request.url.host != "api.openai.com" { XCTAssertFalse(wire.contains(openAIKey)) }
            if request.url.host != GeminiAdapter.apiKeyHost { XCTAssertFalse(wire.contains(geminiKey)) }
        }
        // The explicit sweep (tearDown repeats it for every other scenario).
        h.assertNoSecretsLeaked()
    }
}

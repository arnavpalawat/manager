import XCTest
@testable import ManagerKit

final class GatewayCoreTests: XCTestCase {
    private let pane = UUID()
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let claudeA = Account(vendor: .claude, kind: .subscription, label: "Claude A")
    private let claudeB = Account(vendor: .claude, kind: .apiKey, label: "Claude B")
    private let openAI = Account(vendor: .openai, kind: .apiKey, label: "OpenAI")

    private var clock: FakeClock!
    private var config: FakeConfig!
    private var credentials: FakeCredentials!
    private var transport: FakeTransport!
    private var events: EventLog!
    private var claudeAdapter: FakeAdapter!
    private var openAIAdapter: FakeAdapter!
    private var core: GatewayCore!

    override func setUp() {
        super.setUp()
        clock = FakeClock(start)
        config = FakeConfig()
        credentials = FakeCredentials()
        transport = FakeTransport()
        events = EventLog()
        claudeAdapter = FakeAdapter(host: "claude.test")
        openAIAdapter = FakeAdapter(host: "openai.test", transcodes: true, convertsErrors: true)
        let clock = clock!
        let log = events!
        core = GatewayCore(config: config, credentials: credentials,
                           adapters: [.claude: claudeAdapter, .openai: openAIAdapter],
                           transport: transport, events: { log.append($0) }, now: { clock.now })
    }

    // MARK: Helpers

    /// Points the default selection at a route over `targets` and returns the route.
    @discardableResult
    private func useRoute(_ targets: [RouteTarget], accounts: [Account]? = nil, name: String = "Main") -> Route {
        let route = Route(name: name, chain: targets)
        config.set(GatewaySnapshot(accounts: AccountList(accounts: accounts ?? [claudeA, claudeB, openAI]),
                                   routing: RoutingConfig(routes: [route], defaultSelection: .route(route.id))))
        return route
    }

    private func messages(_ body: String = #"{"model":"claude-opus-4","stream":true}"#) -> GatewayRequest {
        GatewayRequest(pane: pane, method: "POST", path: "/v1/messages",
                       headers: HTTPHeaders([("content-type", "application/json")]), body: Data(body.utf8))
    }

    private func run(_ request: GatewayRequest, sink: CollectingSink = CollectingSink()) async -> CollectingSink {
        await core.handle(request, sink: sink)
        return sink
    }

    private func errorJSON(_ sink: CollectingSink) -> [String: String] {
        guard let object = try? JSONSerialization.jsonObject(with: sink.body) as? [String: Any],
              let error = object["error"] as? [String: String] else { return [:] }
        return error
    }

    private func served(_ events: [GatewayEvent]) -> [GatewayEvent] {
        events.filter { if case .served = $0 { return true } else { return false } }
    }

    // MARK: Probes and direct

    func testConnectionProbesAnswerWithoutContactingAnyUpstream() async {
        useRoute([RouteTarget(accountID: claudeA.id)])
        for request in [GatewayRequest(pane: pane, method: "HEAD", path: "/"),
                        GatewayRequest(pane: pane, method: "GET", path: "/api/hello")] {
            let sink = await run(request)
            XCTAssertEqual(sink.status, 200)
            XCTAssertTrue(sink.body.isEmpty)
            XCTAssertTrue(sink.isCompleteExactlyOnce)
        }
        XCTAssertTrue(transport.requests.isEmpty)
        XCTAssertTrue(credentials.calls.isEmpty)
    }

    func testDirectSelectionRelaysWithTheClientsOwnCredentialAndNoFailover() async {
        config.set(GatewaySnapshot(accounts: AccountList(accounts: [claudeA])))
        transport.script(.reply(429, headers: [("x-reset", "\(start.timeIntervalSince1970 + 60)")], body: "plan limit"))
        let sink = await run(messages())
        XCTAssertEqual(sink.status, 429)
        XCTAssertEqual(String(decoding: sink.body, as: UTF8.self), "plan limit")
        XCTAssertEqual(claudeAdapter.targets.map(\.credential), [.clientOwn])
        XCTAssertEqual(claudeAdapter.targets.first?.account.label, "Direct")
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertTrue(credentials.calls.isEmpty)
        XCTAssertEqual(core.state, RouterState())
        XCTAssertTrue(events.all.isEmpty)
    }

    func testASelectionNamingADeletedRouteFallsBackToDirect() async {
        config.set(GatewaySnapshot(accounts: AccountList(accounts: [claudeA]), paneOverrides: [pane: .route(UUID())]))
        transport.script(.reply(200, body: "ok"))
        _ = await run(messages())
        XCTAssertEqual(claudeAdapter.targets.map(\.credential), [.clientOwn])
    }

    // MARK: Happy path and relaying

    func testSuccessfulReplyIsRelayedUnchangedExceptHopByHopHeaders() async {
        useRoute([RouteTarget(accountID: claudeA.id)])
        transport.script(.reply(200, headers: [
            ("Content-Type", "text/event-stream"), ("Connection", "keep-alive"), ("Keep-Alive", "timeout=5"),
            ("Transfer-Encoding", "chunked"), ("Content-Length", "12"), ("Content-Encoding", "gzip"),
            ("TE", "trailers"), ("Trailer", "x"), ("Upgrade", "h2"), ("Proxy-Authenticate", "Basic"),
            ("Proxy-Authorization", "Basic x"), ("request-id", "req_1"), ("x-evil", "a\r\nset-cookie: b"),
        ], chunks: ["event: a\n", "", "data: 1\n\n"]))
        let sink = await run(messages())
        XCTAssertEqual(sink.status, 200)
        XCTAssertEqual(sink.headers, HTTPHeaders([("Content-Type", "text/event-stream"), ("request-id", "req_1")]))
        XCTAssertEqual(sink.writes, ["event: a\n", "data: 1\n\n"].map { Data($0.utf8) })
        XCTAssertTrue(sink.isCompleteExactlyOnce)
        XCTAssertEqual(transport.requests.first?.url.host, "claude.test")
        XCTAssertEqual(claudeAdapter.targets.first?.credential, .claudeKey("key-Claude A"))
        XCTAssertEqual(events.all, [.served(pane: pane, account: claudeA.id, model: "claude-opus-4")])
    }

    func testServedModelIsTheTargetsNamedModel() async {
        useRoute([RouteTarget(accountID: openAI.id, model: .named("gpt-5"))])
        transport.script(.reply(200, chunks: ["x"]))
        _ = await run(messages())
        XCTAssertEqual(served(events.all), [.served(pane: pane, account: openAI.id, model: "gpt-5")])
    }

    func testHostileRequestedModelIsReportedAsUnknown() async {
        useRoute([RouteTarget(accountID: claudeA.id)])
        transport.script(.reply(200, chunks: ["x"]))
        transport.script(.reply(200, chunks: ["x"]))
        _ = await run(messages(#"{"model":"evil\u001b[31m name"}"#))
        _ = await run(messages("not json"))
        XCTAssertEqual(served(events.all), [.served(pane: pane, account: claudeA.id, model: "unknown"),
                                            .served(pane: pane, account: claudeA.id, model: "unknown")])
    }

    func testUsageIsReportedOnEveryReplyIncludingErrors() async {
        useRoute([RouteTarget(accountID: claudeA.id), RouteTarget(accountID: claudeB.id)])
        transport.script(.reply(429, headers: [("x-usage", "1")]))
        transport.script(.reply(200, headers: [("x-usage", "0.25")], chunks: ["x"]))
        _ = await run(messages())
        let usage = events.all.compactMap { event -> UUID? in
            if case .usage(let account, _) = event { return account } else { return nil }
        }
        XCTAssertEqual(usage, [claudeA.id, claudeB.id])
    }

    // MARK: Failover

    func testLimitedFailsOverToTheNextAccountWithinTheSameRequest() async {
        useRoute([RouteTarget(accountID: claudeA.id), RouteTarget(accountID: claudeB.id)])
        let reset = start.addingTimeInterval(3600)
        transport.script(.reply(429, headers: [("x-reset", "\(reset.timeIntervalSince1970)")], body: "limit"))
        transport.script(.reply(200, chunks: ["served by B"]))
        let sink = await run(messages())
        XCTAssertEqual(sink.status, 200)
        XCTAssertEqual(sink.body, Data("served by B".utf8))
        XCTAssertTrue(sink.isCompleteExactlyOnce)
        let limited = RouterState(health: [claudeA.id: AccountHealth(reason: .limited, until: reset)])
        XCTAssertEqual(events.all, [
            .health(limited),
            .failedOver(pane: pane, from: claudeA.id, to: claudeB.id, reason: .limited),
            .served(pane: pane, account: claudeB.id, model: "claude-opus-4"),
        ])
        XCTAssertEqual(core.state, limited)
        XCTAssertEqual(claudeAdapter.targets.map(\.credential),
                       [.claudeKey("key-Claude A"), .claudeKey("key-Claude B")])
    }

    func testARestedAccountIsNotTriedAgainUnderAnotherModelInTheSameRequest() async {
        useRoute([RouteTarget(accountID: claudeA.id, model: .named("m1")),
                  RouteTarget(accountID: claudeA.id, model: .named("m2")),
                  RouteTarget(accountID: claudeB.id)])
        transport.script(.reply(429))
        transport.script(.reply(200, chunks: ["B"]))
        _ = await run(messages())
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertTrue(events.all.contains(.failedOver(pane: pane, from: claudeA.id, to: claudeB.id, reason: .limited)))
    }

    func testUnauthorizedRetriesTheSameAccountOnceWithAForcedRefresh() async {
        useRoute([RouteTarget(accountID: claudeA.id), RouteTarget(accountID: claudeB.id)])
        transport.script(.reply(401, body: "expired"))
        transport.script(.reply(200, chunks: ["ok"]))
        let sink = await run(messages())
        XCTAssertEqual(sink.body, Data("ok".utf8))
        XCTAssertEqual(credentials.calls.map(\.account), [claudeA.id, claudeA.id])
        XCTAssertEqual(credentials.calls.map(\.forceRefresh), [false, true])
        XCTAssertEqual(core.state, RouterState())
        XCTAssertEqual(served(events.all), [.served(pane: pane, account: claudeA.id, model: "claude-opus-4")])
    }

    func testUnauthorizedTwiceMovesOnAndBlocksTheAccountUntilCleared() async {
        useRoute([RouteTarget(accountID: claudeA.id), RouteTarget(accountID: claudeB.id)])
        transport.script(.reply(401))
        transport.script(.reply(401))
        transport.script(.reply(200, chunks: ["B"]))
        let sink = await run(messages())
        XCTAssertEqual(sink.body, Data("B".utf8))
        let blocked = RouterState(health: [claudeA.id: AccountHealth(reason: .unauthorized, until: nil)])
        XCTAssertEqual(core.state, blocked)
        XCTAssertEqual(Array(events.all.prefix(2)), [
            .health(blocked), .failedOver(pane: pane, from: claudeA.id, to: claudeB.id, reason: .unauthorized),
        ])

        clock.advance(30 * 86400)
        transport.script(.reply(200, chunks: ["B again"]))
        _ = await run(messages())
        XCTAssertEqual(claudeAdapter.targets.last?.account.id, claudeB.id)
        XCTAssertEqual(core.state, blocked)

        core.clearHealth(account: claudeA.id)
        transport.script(.reply(200, chunks: ["A"]))
        let again = await run(messages())
        XCTAssertEqual(again.body, Data("A".utf8))
    }

    func testMissingOrRejectedCredentialMarksTheAccountAndFailsOver() async {
        useRoute([RouteTarget(accountID: claudeA.id), RouteTarget(accountID: openAI.id),
                  RouteTarget(accountID: claudeB.id)])
        credentials.fail(claudeA.id, with: CredentialError.missing)
        credentials.fail(openAI.id, with: CredentialError.loginRequired("refresh token revoked"))
        transport.script(.reply(200, chunks: ["B"]))
        let sink = await run(messages())
        XCTAssertEqual(sink.body, Data("B".utf8))
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(core.state.health[claudeA.id], AccountHealth(reason: .unauthorized, until: nil))
        XCTAssertEqual(core.state.health[openAI.id], AccountHealth(reason: .unauthorized, until: nil))
        let failovers = events.all.filter { if case .failedOver = $0 { return true } else { return false } }
        XCTAssertEqual(failovers, [
            .failedOver(pane: pane, from: claudeA.id, to: openAI.id, reason: .unauthorized),
            .failedOver(pane: pane, from: openAI.id, to: claudeB.id, reason: .unauthorized),
        ])
    }

    func testTransientCredentialFailureMovesOnWithoutMarkingTheAccount() async {
        useRoute([RouteTarget(accountID: claudeA.id), RouteTarget(accountID: claudeB.id)])
        credentials.fail(claudeA.id, with: CredentialError.transient("token endpoint down"))
        transport.script(.reply(200, chunks: ["B"]))
        let sink = await run(messages())
        XCTAssertEqual(sink.body, Data("B".utf8))
        XCTAssertEqual(core.state, RouterState())
    }

    func testEveryAccountLimitedReplies429WithRetryAfterAndAnthropicErrorJSON() async {
        let route = useRoute([RouteTarget(accountID: claudeA.id), RouteTarget(accountID: claudeB.id)],
                             name: "Work")
        transport.script(.reply(429, headers: [("x-reset", "\(start.timeIntervalSince1970 + 90)")]))
        transport.script(.reply(429))
        let sink = await run(messages())
        XCTAssertEqual(sink.status, 429)
        XCTAssertEqual(sink.headers["retry-after"], "90")
        XCTAssertEqual(sink.headers["content-type"], "application/json")
        XCTAssertEqual(errorJSON(sink)["type"], "rate_limit_error")
        XCTAssertTrue(errorJSON(sink)["message"]?.contains("route \(route.name)") == true)
        XCTAssertTrue(errorJSON(sink)["message"]?.contains("90 seconds") == true)
        XCTAssertTrue(sink.isCompleteExactlyOnce)
        XCTAssertEqual(events.all.last, .failedOver(pane: pane, from: claudeB.id, to: nil, reason: .limited))

        clock.advance(10)
        let again = await run(messages())
        XCTAssertEqual(again.status, 429)
        XCTAssertEqual(again.headers["retry-after"], "80")
        XCTAssertEqual(transport.requests.count, 2)
    }

    func testExhaustedChainWithoutAnyResetTimeAsksForFiveMinutes() async {
        useRoute([RouteTarget(accountID: claudeA.id)])
        credentials.fail(claudeA.id, with: CredentialError.missing)
        let sink = await run(messages())
        XCTAssertEqual(sink.status, 429)
        XCTAssertEqual(sink.headers["retry-after"], "300")
    }

    func testTransientReplyIsRelayedUntouchedWithoutFailover() async {
        useRoute([RouteTarget(accountID: claudeA.id), RouteTarget(accountID: claudeB.id)])
        transport.script(.reply(529, headers: [("content-type", "application/json"), ("content-length", "10"),
                                               ("x-should-retry", "true")], body: "overloaded"))
        let sink = await run(messages())
        XCTAssertEqual(sink.status, 529)
        XCTAssertEqual(sink.headers, HTTPHeaders([("content-type", "application/json"), ("x-should-retry", "true")]))
        XCTAssertEqual(sink.body, Data("overloaded".utf8))
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(core.state, RouterState())
        XCTAssertTrue(events.all.isEmpty)
    }

    func testOtherErrorsFromATranslatingVendorUseItsErrorReply() async {
        useRoute([RouteTarget(accountID: openAI.id), RouteTarget(accountID: claudeA.id)])
        transport.script(.reply(400, body: "bad"))
        let sink = await run(messages())
        XCTAssertEqual(sink.status, 400)
        XCTAssertEqual(sink.body, Data("converted:bad".utf8))
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testMalformedRequestStopsWith400() async {
        useRoute([RouteTarget(accountID: openAI.id), RouteTarget(accountID: claudeA.id)])
        openAIAdapter.buildError = .malformedRequest("messages must be an array")
        let sink = await run(messages())
        XCTAssertEqual(sink.status, 400)
        XCTAssertEqual(errorJSON(sink)["type"], "invalid_request_error")
        XCTAssertEqual(errorJSON(sink)["message"], "messages must be an array")
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testUnsupportedRequestOrMissingAdapterMovesToTheNextTarget() async {
        let gemini = Account(vendor: .gemini, kind: .apiKey, label: "Gemini")
        useRoute([RouteTarget(accountID: gemini.id), RouteTarget(accountID: openAI.id),
                  RouteTarget(accountID: claudeA.id)], accounts: [gemini, openAI, claudeA])
        openAIAdapter.buildError = .unsupported("images are not supported")
        transport.script(.reply(200, chunks: ["A"]))
        let sink = await run(messages())
        XCTAssertEqual(sink.body, Data("A".utf8))
        XCTAssertEqual(core.state, RouterState())
    }

    func testUnsupportedOnEveryTargetReplies400() async {
        useRoute([RouteTarget(accountID: openAI.id)])
        openAIAdapter.buildError = .unsupported("images are not supported")
        let sink = await run(messages())
        XCTAssertEqual(sink.status, 400)
        XCTAssertTrue(errorJSON(sink)["message"]?.contains("images are not supported") == true)
    }

    func testTransportErrorMovesOnAndOnTheLastTargetReplies502WithoutLeakingDetails() async {
        useRoute([RouteTarget(accountID: claudeA.id), RouteTarget(accountID: claudeB.id)])
        transport.script(.error(FakeError(text: "https://x/?key=key-Claude A refused")))
        transport.script(.reply(200, chunks: ["B"]))
        let first = await run(messages())
        XCTAssertEqual(first.body, Data("B".utf8))
        XCTAssertEqual(core.state, RouterState())

        transport.script(.error(FakeError(text: "key-Claude A")))
        transport.script(.error(FakeError(text: "key-Claude B")))
        let sink = await run(messages())
        XCTAssertEqual(sink.status, 502)
        XCTAssertEqual(errorJSON(sink)["type"], "api_error")
        XCTAssertFalse(String(decoding: sink.body, as: UTF8.self).contains("key-"))
        XCTAssertTrue(sink.isCompleteExactlyOnce)
    }

    // MARK: Transcoding and broken streams

    func testTranscoderOutputIsStreamedAndFinished() async {
        useRoute([RouteTarget(accountID: openAI.id, model: .named("gpt-5"))])
        transport.script(.reply(200, headers: [("content-type", "application/x-ndjson")], chunks: ["a", "", "b"]))
        let sink = await run(messages())
        XCTAssertEqual(sink.status, 200)
        XCTAssertEqual(sink.headers, HTTPHeaders([("content-type", "text/event-stream")]))
        XCTAssertEqual(sink.writes, ["<a>", "<b>", "END"].map { Data($0.utf8) })
        XCTAssertTrue(sink.isCompleteExactlyOnce)
    }

    func testTranscoderReportsAnUpstreamThatBreaksOffMidway() async {
        useRoute([RouteTarget(accountID: openAI.id)])
        transport.script(.reply(200, chunks: ["a"], failsAfterChunks: true))
        let sink = await run(messages())
        XCTAssertEqual(sink.writes.map { String(decoding: $0, as: UTF8.self) },
                       ["<a>", "FAIL:The reply from OpenAI broke off."])
        XCTAssertTrue(sink.isCompleteExactlyOnce)
    }

    func testRelayedStreamThatBreaksOffMidwayJustEnds() async {
        useRoute([RouteTarget(accountID: claudeA.id)])
        transport.script(.reply(200, chunks: ["part"], failsAfterChunks: true))
        let sink = await run(messages())
        XCTAssertEqual(sink.writes, [Data("part".utf8)])
        XCTAssertTrue(sink.isCompleteExactlyOnce)
    }

    func testClientGoingAwayEndsTheWorkQuietly() async {
        useRoute([RouteTarget(accountID: claudeA.id)])
        transport.script(.reply(200, chunks: ["a", "b", "c"]))
        let sink = CollectingSink(failWrites: true)
        _ = await run(messages(), sink: sink)
        XCTAssertEqual(sink.parts.count, 1)
        XCTAssertEqual(sink.status, 200)
    }

    func testCancelledRequestStillCompletesTheReply() async {
        useRoute([RouteTarget(accountID: claudeA.id)])
        let sink = CollectingSink()
        let request = messages()
        let core = core!
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await core.handle(request, sink: sink)
        }
        await task.value
        XCTAssertTrue(sink.isCompleteExactlyOnce)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    // MARK: Transcoded reply status

    /// Every error type a transcoder may report, with the status Anthropic would have sent.
    private let errorStatuses: [(String, Int)] = [
        ("rate_limit_error", 429), ("overloaded_error", 529), ("invalid_request_error", 400),
        ("authentication_error", 401), ("permission_error", 403), ("not_found_error", 404),
        ("request_too_large", 413), ("api_error", 500), ("something_new", 500),
    ]

    private func errorObject(_ type: String) -> Data {
        Data(#"{"type":"error","error":{"type":"\#(type)","message":"upstream said no"}}"#.utf8)
    }

    private func errorEvent(_ type: String) -> Data {
        SSEEvent(event: "error", data: String(decoding: errorObject(type), as: UTF8.self)).encoded
    }

    private func useTranscoder(_ make: @escaping () -> StreamTranscoder) {
        useRoute([RouteTarget(accountID: openAI.id)])
        openAIAdapter.makeTranscoder = make
    }

    /// Waits until the sink holds `count` parts; a short deadline keeps a regression from hanging.
    private func waitForParts(_ sink: CollectingSink, _ count: Int) async {
        let deadline = Date().addingTimeInterval(5)
        while sink.parts.count < count && Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    func testOnlyALiteralTrueStreamMemberMeansStreaming() {
        XCTAssertTrue(GatewayCore.isStreaming(Data(#"{"model":"m","stream":true}"#.utf8)))
        for body in [#"{"model":"m"}"#, #"{"stream":false}"#, #"{"stream":1}"#, #"{"stream":"true"}"#,
                     #"{"nested":{"stream":true}}"#, "not json", ""] {
            XCTAssertFalse(GatewayCore.isStreaming(Data(body.utf8)), body)
        }
    }

    func testNonStreamingSuccessIsCollectedAndSentWithItsLength() async {
        let message = Data(#"{"type":"message","id":"msg_1","content":[]}"#.utf8)
        useTranscoder { ScriptedTranscoder(streaming: false, onFinish: { message }) }
        for body in [#"{"model":"m"}"#, #"{"model":"m","stream":false}"#] {
            transport.script(.reply(200, chunks: ["a", "b"]))
            let sink = await run(messages(body))
            XCTAssertEqual(sink.parts, [
                .head(200, HTTPHeaders([("content-type", "application/json"),
                                        ("content-length", String(message.count))])),
                .write(message), .end,
            ])
        }
    }

    func testNonStreamingUpstreamBreakingOffGetsTheErrorsStatus() async {
        for (type, status) in errorStatuses {
            useTranscoder { [errorObject] in
                ScriptedTranscoder(streaming: false, onFinish: { Data("unexpected".utf8) },
                                   onFail: { _ in errorObject(type) })
            }
            transport.script(.reply(200, chunks: ["a"], failsAfterChunks: true))
            let sink = await run(messages(#"{"model":"m"}"#))
            XCTAssertEqual(sink.status, status, type)
            XCTAssertEqual(sink.headers["content-type"], "application/json", type)
            XCTAssertEqual(sink.headers["content-length"], String(errorObject(type).count), type)
            XCTAssertEqual(sink.body, errorObject(type), type)
            XCTAssertTrue(sink.isCompleteExactlyOnce, type)
        }
    }

    func testNonStreamingErrorBodyFromFinishGetsTheErrorsStatus() async {
        for (type, status) in errorStatuses {
            useTranscoder { [errorObject] in ScriptedTranscoder(streaming: false, onFinish: { errorObject(type) }) }
            transport.script(.reply(200, chunks: []))
            let sink = await run(messages(#"{"model":"m"}"#))
            XCTAssertEqual(sink.status, status, type)
            XCTAssertEqual(sink.body, errorObject(type), type)
            XCTAssertTrue(sink.isCompleteExactlyOnce, type)
        }
    }

    func testNonStreamingReplyOverTheBufferLimitIsRefusedWith502() async {
        let half = GatewayCore.maxSingleReplyBytes / 2 + 1
        useTranscoder {
            ScriptedTranscoder(streaming: false, onFeed: { _ in Data(count: half) }, onFinish: { Data("END".utf8) })
        }
        transport.script(.reply(200, chunks: ["a", "b", "c"]))
        let sink = await run(messages(#"{"model":"m"}"#))
        XCTAssertEqual(sink.status, 502)
        XCTAssertEqual(errorJSON(sink)["type"], "api_error")
        XCTAssertTrue(sink.isCompleteExactlyOnce)
        XCTAssertNil(sink.body.range(of: Data("END".utf8)))
    }

    func testStreamingSuccessIsRelayedBeforeTheUpstreamEnds() async {
        useTranscoder {
            ScriptedTranscoder(streaming: true, onFeed: { Data("<\(String(decoding: $0, as: UTF8.self))>".utf8) },
                               onFinish: { Data("END".utf8) })
        }
        let (body, upstream) = AsyncThrowingStream<Data, Error>.makeStream()
        transport.script(.live(200, body))
        let sink = CollectingSink()
        let request = messages()
        let core = core!
        let task = Task { await core.handle(request, sink: sink) }
        upstream.yield(Data("a".utf8))
        await waitForParts(sink, 2)
        XCTAssertEqual(sink.parts, [
            .head(200, HTTPHeaders([("content-type", "text/event-stream"), ("cache-control", "no-cache")])),
            .write(Data("<a>".utf8)),
        ])
        upstream.yield(Data("b".utf8))
        upstream.finish()
        await task.value
        XCTAssertEqual(sink.writes, ["<a>", "<b>", "END"].map { Data($0.utf8) })
        XCTAssertTrue(sink.isCompleteExactlyOnce)
    }

    func testStreamingFailureBeforeAnyByteGetsTheErrorsStatus() async {
        for (type, status) in errorStatuses {
            useTranscoder { [errorEvent] in ScriptedTranscoder(streaming: true, onFail: { _ in errorEvent(type) }) }
            transport.script(.reply(200, chunks: ["ignored"], failsAfterChunks: true))
            let sink = await run(messages())
            XCTAssertEqual(sink.status, status, type)
            XCTAssertEqual(sink.headers, HTTPHeaders([("content-type", "application/json"),
                                                      ("content-length", String(errorObject(type).count))]), type)
            XCTAssertEqual(sink.body, errorObject(type), type)
            XCTAssertTrue(sink.isCompleteExactlyOnce, type)
        }
        // An empty upstream the transcoder itself reports as failed from `finish`.
        useTranscoder { [errorEvent] in ScriptedTranscoder(streaming: true, onFinish: { errorEvent("overloaded_error") }) }
        transport.script(.reply(200, chunks: []))
        let empty = await run(messages())
        XCTAssertEqual(empty.status, 529)
        XCTAssertEqual(empty.body, errorObject("overloaded_error"))
    }

    func testStreamingFailureAfterBytesStaysAnErrorEventInTheStream() async {
        let start = Data("event: message_start\ndata: {}\n\n".utf8)
        useTranscoder { [errorEvent] in
            ScriptedTranscoder(streaming: true, onFeed: { _ in start }, onFail: { _ in errorEvent("overloaded_error") })
        }
        transport.script(.reply(200, chunks: ["a"], failsAfterChunks: true))
        let sink = await run(messages())
        XCTAssertEqual(sink.status, 200)
        XCTAssertEqual(sink.writes, [start, errorEvent("overloaded_error")])
        XCTAssertTrue(sink.isCompleteExactlyOnce)

        // Output that already starts a message is never turned into an error status.
        useTranscoder { [errorEvent] in
            ScriptedTranscoder(streaming: true, onFail: { _ in start + errorEvent("overloaded_error") })
        }
        transport.script(.reply(200, chunks: [], failsAfterChunks: true))
        let together = await run(messages())
        XCTAssertEqual(together.status, 200)
        XCTAssertEqual(together.body, start + errorEvent("overloaded_error"))
    }

    func testStreamingCancellationEndsTheStreamWithoutATail() async {
        useTranscoder { ScriptedTranscoder(streaming: true, onFeed: { $0 }, onFinish: { Data("END".utf8) }) }
        let (body, upstream) = AsyncThrowingStream<Data, Error>.makeStream()
        transport.script(.live(200, body))
        let sink = CollectingSink()
        let request = messages()
        let core = core!
        let task = Task { await core.handle(request, sink: sink) }
        upstream.yield(Data("a".utf8))
        await waitForParts(sink, 2)
        task.cancel()
        await task.value
        XCTAssertEqual(sink.status, 200)
        XCTAssertEqual(sink.writes, [Data("a".utf8)])
        XCTAssertTrue(sink.isCompleteExactlyOnce)
    }

    func testCancellationBeforeAnyOutputRepliesWithAnErrorInBothModes() async {
        for body in [#"{"model":"m","stream":true}"#, #"{"model":"m"}"#] {
            let streaming = body.contains("stream")
            useTranscoder { ScriptedTranscoder(streaming: streaming, onFinish: { Data("END".utf8) }) }
            let (upstreamBody, upstream) = AsyncThrowingStream<Data, Error>.makeStream()
            transport.script(.live(200, upstreamBody))
            let sink = CollectingSink()
            let request = messages(body)
            let core = core!
            let sent = transport.requests.count
            let task = Task { await core.handle(request, sink: sink) }
            upstream.yield(Data("a".utf8))
            await waitForTransport(sent + 1)
            task.cancel()
            await task.value
            XCTAssertEqual(sink.status, 502, body)
            XCTAssertEqual(errorJSON(sink)["type"], "api_error", body)
            XCTAssertNil(sink.body.range(of: Data("END".utf8)), body)
            XCTAssertTrue(sink.isCompleteExactlyOnce, body)
        }
    }

    private func waitForTransport(_ count: Int) async {
        let deadline = Date().addingTimeInterval(5)
        while transport.requests.count < count && Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        // The core reaches the body loop right after the transport returns.
        try? await Task.sleep(nanoseconds: 20_000_000)
    }

    // MARK: Other paths

    func testCountTokensAndModelsAreRelayedToAClaudeFirstTarget() async {
        useRoute([RouteTarget(accountID: claudeA.id), RouteTarget(accountID: openAI.id)])
        transport.script(.reply(200, body: #"{"input_tokens":42}"#))
        transport.script(.reply(429, body: "limited"))
        let count = await run(GatewayRequest(pane: pane, method: "POST", path: "/v1/messages/count_tokens",
                                             body: Data("{}".utf8)))
        XCTAssertEqual(count.body, Data(#"{"input_tokens":42}"#.utf8))
        let models = await run(GatewayRequest(pane: pane, method: "GET", path: "/v1/models"))
        XCTAssertEqual(models.status, 429)
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertEqual(core.state, RouterState())
    }

    func testCountTokensIsEstimatedAndOtherPaths404ForANonClaudeFirstTarget() async {
        useRoute([RouteTarget(accountID: openAI.id), RouteTarget(accountID: claudeA.id)])
        let body = Data(repeating: 0x61, count: 400)
        let count = await run(GatewayRequest(pane: pane, method: "POST", path: "/v1/messages/count_tokens", body: body))
        XCTAssertEqual(count.status, 200)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: count.body) as? [String: Int], ["input_tokens": 100])
        let tiny = await run(GatewayRequest(pane: pane, method: "POST", path: "/v1/messages/count_tokens"))
        XCTAssertEqual(try JSONSerialization.jsonObject(with: tiny.body) as? [String: Int], ["input_tokens": 1])

        let models = await run(GatewayRequest(pane: pane, method: "GET", path: "/v1/models\r\n<script>"))
        XCTAssertEqual(models.status, 404)
        XCTAssertEqual(errorJSON(models)["type"], "not_found_error")
        XCTAssertFalse(errorJSON(models)["message"]?.contains("<") ?? true)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testRouteWithoutUsableAccountsReplies400NamingIt() async {
        var disabled = claudeA
        disabled.enabled = false
        useRoute([RouteTarget(accountID: disabled.id), RouteTarget(accountID: UUID())],
                 accounts: [disabled], name: "Empty")
        let sink = await run(messages())
        XCTAssertEqual(sink.status, 400)
        XCTAssertEqual(errorJSON(sink)["type"], "invalid_request_error")
        XCTAssertTrue(errorJSON(sink)["message"]?.contains("Empty") == true)
        useRoute([], name: "Nothing")
        let empty = await run(messages())
        XCTAssertEqual(empty.status, 400)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    // MARK: Health, config and clock

    func testSkipAndClearHealthChangeStateAndEmitEvents() async {
        useRoute([RouteTarget(accountID: claudeA.id), RouteTarget(accountID: claudeB.id)])
        core.skip(account: claudeA.id, for: 600)
        let skipped = RouterState(health: [claudeA.id: AccountHealth(reason: .skipped,
                                                                     until: start.addingTimeInterval(600))])
        XCTAssertEqual(core.state, skipped)
        transport.script(.reply(200, chunks: ["B"]))
        let sink = await run(messages())
        XCTAssertEqual(sink.body, Data("B".utf8))

        core.skip(account: claudeB.id, for: .nan)
        core.clearHealth(account: nil)
        XCTAssertEqual(core.state, RouterState())
        core.clearHealth(account: nil)
        XCTAssertEqual(events.all.filter { if case .health = $0 { return true } else { return false } }, [
            .health(skipped),
            .health(RouterState(health: [claudeA.id: skipped.health[claudeA.id]!,
                                         claudeB.id: AccountHealth(reason: .skipped, until: start)])),
            .health(RouterState()),
        ])
    }

    func testConfigIsReadAgainOnEveryRequest() async {
        useRoute([RouteTarget(accountID: claudeA.id)])
        transport.script(.reply(200, chunks: ["A"]))
        _ = await run(messages())
        useRoute([RouteTarget(accountID: claudeB.id)])
        transport.script(.reply(200, chunks: ["B"]))
        let sink = await run(messages())
        XCTAssertEqual(sink.body, Data("B".utf8))
        XCTAssertEqual(claudeAdapter.targets.map(\.account.id), [claudeA.id, claudeB.id])
    }

    func testCooldownExpiresWithTheInjectedClock() async {
        useRoute([RouteTarget(accountID: claudeA.id), RouteTarget(accountID: claudeB.id)])
        transport.script(.reply(429))
        transport.script(.reply(200, chunks: ["B"]))
        _ = await run(messages())
        XCTAssertEqual(core.state.health[claudeA.id]?.until, start.addingTimeInterval(Router.defaultCooldown))

        clock.advance(Router.defaultCooldown - 1)
        transport.script(.reply(200, chunks: ["B"]))
        _ = await run(messages())
        XCTAssertEqual(claudeAdapter.targets.last?.account.id, claudeB.id)

        clock.advance(1)
        transport.script(.reply(200, chunks: ["A"]))
        let sink = await run(messages())
        XCTAssertEqual(sink.body, Data("A".utf8))
        XCTAssertEqual(core.state, RouterState())
        XCTAssertEqual(events.all.last, .served(pane: pane, account: claudeA.id, model: "claude-opus-4"))
    }
}

// MARK: Fakes

private struct FakeError: Error, CustomStringConvertible {
    var text: String
    var description: String { text }
}

private final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) { current = start }

    var now: Date { lock.withLock { current } }

    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

private final class FakeConfig: GatewayConfigSource, @unchecked Sendable {
    private let lock = NSLock()
    private var value = GatewaySnapshot()

    func set(_ snapshot: GatewaySnapshot) { lock.withLock { value = snapshot } }

    func snapshot() -> GatewaySnapshot { lock.withLock { value } }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [GatewayEvent] = []

    var all: [GatewayEvent] { lock.withLock { events } }

    func append(_ event: GatewayEvent) { lock.withLock { events.append(event) } }
}

/// Hands out `claudeKey("key-<label>")` unless told to fail for an account.
private final class FakeCredentials: CredentialSource, @unchecked Sendable {
    struct Call { var account: UUID; var forceRefresh: Bool }

    private let lock = NSLock()
    private var failures: [UUID: Error] = [:]
    private var log: [Call] = []

    var calls: [Call] { lock.withLock { log } }

    func fail(_ account: UUID, with error: Error) { lock.withLock { failures[account] = error } }

    func credential(for account: Account, forceRefresh: Bool) async throws -> Credential {
        let failure: Error? = lock.withLock {
            log.append(Call(account: account.id, forceRefresh: forceRefresh))
            return failures[account.id]
        }
        if let failure { throw failure }
        return .claudeKey("key-" + account.label)
    }
}

/// Plays scripted replies in order; an unscripted request fails like an unreachable host.
private final class FakeTransport: HTTPTransport, @unchecked Sendable {
    enum Step {
        case reply(Int, headers: [(String, String)] = [], chunks: [String] = [], failsAfterChunks: Bool = false)
        /// A body the test feeds itself, to observe what reaches the sink before the upstream ends.
        case live(Int, AsyncThrowingStream<Data, Error>)
        case error(Error)

        static func reply(_ status: Int, headers: [(String, String)] = [], body: String) -> Step {
            .reply(status, headers: headers, chunks: [body])
        }
    }

    private let lock = NSLock()
    private var steps: [Step] = []
    private var log: [OutboundRequest] = []

    var requests: [OutboundRequest] { lock.withLock { log } }

    func script(_ step: Step) { lock.withLock { steps.append(step) } }

    func send(_ request: OutboundRequest) async throws -> InboundResponse {
        let step: Step? = lock.withLock {
            log.append(request)
            return steps.isEmpty ? nil : steps.removeFirst()
        }
        switch step {
        case nil:
            throw FakeError(text: "unscripted request")
        case .error(let error):
            throw error
        case .live(let status, let body):
            return InboundResponse(status: status, headers: HTTPHeaders(), body: body)
        case .reply(let status, let headers, let chunks, let fails):
            let body = AsyncThrowingStream<Data, Error> { continuation in
                for chunk in chunks { continuation.yield(Data(chunk.utf8)) }
                continuation.finish(throwing: fails ? FakeError(text: "connection reset") : nil)
            }
            return InboundResponse(status: status, headers: HTTPHeaders(headers), body: body)
        }
    }
}

/// Wraps each chunk in angle brackets so tests can tell transcoded output from raw bytes.
private struct FakeTranscoder: StreamTranscoder {
    var responseHeaders: HTTPHeaders { HTTPHeaders([("content-type", "text/event-stream")]) }

    mutating func feed(_ chunk: Data) -> Data {
        chunk.isEmpty ? Data() : Data("<\(String(decoding: chunk, as: UTF8.self))>".utf8)
    }

    mutating func finish() -> Data { Data("END".utf8) }

    mutating func fail(_ message: String) -> Data { Data("FAIL:\(message)".utf8) }
}

/// Behaves like a real transcoder in the chosen mode: headers by `streaming`, output by closure.
private struct ScriptedTranscoder: StreamTranscoder {
    var streaming: Bool
    var onFeed: (Data) -> Data = { _ in Data() }
    var onFinish: () -> Data = { Data() }
    var onFail: (String) -> Data = { _ in Data() }

    var responseHeaders: HTTPHeaders {
        streaming ? HTTPHeaders([("content-type", "text/event-stream"), ("cache-control", "no-cache")])
            : HTTPHeaders([("content-type", "application/json")])
    }

    mutating func feed(_ chunk: Data) -> Data { onFeed(chunk) }

    mutating func finish() -> Data { onFinish() }

    mutating func fail(_ message: String) -> Data { onFail(message) }
}

/// Classifies by status: 2xx success, 429 limited (reset from `x-reset`), 401 unauthorized,
/// 5xx transient, anything else other.
private final class FakeAdapter: VendorAdapter, @unchecked Sendable {
    private let lock = NSLock()
    private let host: String
    private let transcodes: Bool
    private let convertsErrors: Bool
    private var _buildError: AdapterError?
    private var _makeTranscoder: (() -> StreamTranscoder)?
    private var _targets: [ResolvedTarget] = []

    init(host: String, transcodes: Bool = false, convertsErrors: Bool = false) {
        self.host = host
        self.transcodes = transcodes
        self.convertsErrors = convertsErrors
    }

    var buildError: AdapterError? {
        get { lock.withLock { _buildError } }
        set { lock.withLock { _buildError = newValue } }
    }

    /// Replaces `FakeTranscoder` for the replies that follow.
    var makeTranscoder: (() -> StreamTranscoder)? {
        get { lock.withLock { _makeTranscoder } }
        set { lock.withLock { _makeTranscoder = newValue } }
    }

    var targets: [ResolvedTarget] { lock.withLock { _targets } }

    func upstreamRequest(_ inbound: GatewayRequest, target: ResolvedTarget) throws -> OutboundRequest {
        let error: AdapterError? = lock.withLock {
            _targets.append(target)
            return _buildError
        }
        if let error { throw error }
        return OutboundRequest(method: inbound.method, url: URL(string: "https://\(host)\(inbound.path)")!,
                               body: inbound.body)
    }

    func outcome(status: Int, headers: HTTPHeaders, errorBody: Data, now: Date) -> UpstreamOutcome {
        switch status {
        case 200..<300: return .success
        case 429: return .limited(until: headers["x-reset"].flatMap(Double.init).map(Date.init(timeIntervalSince1970:)))
        case 401: return .unauthorized
        case 500...: return .transient
        default: return .other
        }
    }

    func usage(headers: HTTPHeaders, now: Date) -> AccountUsageSample? {
        guard let used = headers["x-usage"].flatMap(Double.init) else { return nil }
        return AccountUsageSample(windows: [UsageWindow(label: "5h", utilization: used)], at: now)
    }

    func transcoder(for inbound: GatewayRequest, target: ResolvedTarget) -> StreamTranscoder? {
        guard transcodes else { return nil }
        return makeTranscoder?() ?? FakeTranscoder()
    }

    func errorReply(status: Int, headers: HTTPHeaders, body: Data) -> GatewayReply? {
        convertsErrors ? GatewayReply(status: status, body: Data("converted:".utf8) + body) : nil
    }
}

/// Records every call; with `failWrites` it behaves like a client that hung up after the head.
private final class CollectingSink: ResponseSink, @unchecked Sendable {
    enum Part: Equatable { case head(Int, HTTPHeaders), write(Data), end }

    private let lock = NSLock()
    private let failWrites: Bool
    private var _parts: [Part] = []

    init(failWrites: Bool = false) { self.failWrites = failWrites }

    var parts: [Part] { lock.withLock { _parts } }

    var status: Int? {
        if case .head(let status, _)? = parts.first { return status }
        return nil
    }

    var headers: HTTPHeaders {
        if case .head(_, let headers)? = parts.first { return headers }
        return HTTPHeaders()
    }

    var writes: [Data] { parts.compactMap { if case .write(let d) = $0 { return d } else { return nil } } }

    var body: Data { writes.reduce(Data(), +) }

    /// One head first, one end last, and nothing but writes between them.
    var isCompleteExactlyOnce: Bool {
        let p = parts
        guard p.count >= 2, case .head = p.first!, p.last == .end else { return false }
        return p.dropFirst().dropLast().allSatisfy { if case .write = $0 { return true } else { return false } }
    }

    func head(status: Int, headers: HTTPHeaders) async throws {
        lock.withLock { _parts.append(.head(status, headers)) }
    }

    func write(_ data: Data) async throws {
        if failWrites { throw FakeError(text: "broken pipe") }
        lock.withLock { _parts.append(.write(data)) }
    }

    func end() async throws {
        lock.withLock { _parts.append(.end) }
    }
}

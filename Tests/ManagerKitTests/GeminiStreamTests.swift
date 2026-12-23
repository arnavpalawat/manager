import XCTest
@testable import ManagerKit

final class GeminiStreamTests: XCTestCase {
    private struct Event: Equatable, CustomStringConvertible {
        var name: String
        var data: JSONValue
        var description: String { "\(name) \(data.serializedString(sortedKeys: true))" }
    }

    // MARK: Helpers

    private func transcoder(streaming: Bool = true, backend: GeminiBackend = .apiKey,
                            names: GeminiToolNames = GeminiToolNames([String]()),
                            cache: GeminiSignatureCache? = nil) -> GeminiStreamTranscoder {
        GeminiStreamTranscoder(model: "gemini-2.5-pro", streaming: streaming, backend: backend, names: names,
                               signatures: cache, messageID: "msg_test")
    }

    private func sse(_ json: JSONValue) -> Data { Data(("data: " + json.serializedString() + "\r\n\r\n").utf8) }

    private func chunk(_ parts: [JSONValue], finish: String? = nil, usage: JSONValue? = nil,
                       responseID: String = "resp-1") -> JSONValue {
        var candidate: JSONObject = ["content": ["role": "model", "parts": .array(parts)], "index": 0]
        if let finish { candidate["finishReason"] = .string(finish) }
        var o: JSONObject = ["candidates": [.object(candidate)], "modelVersion": "gemini-2.5-pro",
                             "responseId": .string(responseID)]
        if let usage { o["usageMetadata"] = usage }
        return .object(o)
    }

    private func run(_ t: inout GeminiStreamTranscoder, _ chunks: [Data]) -> Data {
        var out = Data()
        for c in chunks { out += t.feed(c) }
        out += t.finish()
        return out
    }

    private func events(_ data: Data, file: StaticString = #filePath, line: UInt = #line) -> [Event] {
        var parser = SSEParser()
        return parser.feed(data).map { sse in
            guard let json = try? JSONValue(parsing: sse.data) else {
                XCTFail("payload is not JSON: \(sse.data)", file: file, line: line)
                return Event(name: sse.event ?? "", data: nil)
            }
            XCTAssertEqual(json["type"]?.asString, sse.event, file: file, line: line)
            return Event(name: sse.event ?? "", data: json)
        }
    }

    private func assertEvents(_ got: [Event], _ expected: [Event], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(got.count, expected.count, "\(got)", file: file, line: line)
        for (n, (g, e)) in zip(got, expected).enumerated() {
            XCTAssertEqual(g, e, "event \(n)", file: file, line: line)
        }
    }

    private func start(input: Int64 = 0, cacheRead: Int64 = 0) -> Event {
        Event(name: "message_start", data: [
            "type": "message_start",
            "message": ["id": "msg_test", "type": "message", "role": "assistant", "model": "gemini-2.5-pro",
                        "content": [], "stop_reason": nil, "stop_sequence": nil,
                        "usage": ["input_tokens": .int(input), "output_tokens": 0, "cache_creation_input_tokens": 0,
                                  "cache_read_input_tokens": .int(cacheRead)]],
        ])
    }

    private func blockStart(_ index: Int64, _ block: JSONValue) -> Event {
        Event(name: "content_block_start",
              data: ["type": "content_block_start", "index": .int(index), "content_block": block])
    }

    private func delta(_ index: Int64, _ body: JSONValue) -> Event {
        Event(name: "content_block_delta", data: ["type": "content_block_delta", "index": .int(index), "delta": body])
    }

    private func blockStop(_ index: Int64) -> Event {
        Event(name: "content_block_stop", data: ["type": "content_block_stop", "index": .int(index)])
    }

    private func end(_ reason: String, input: Int64 = 0, output: Int64 = 0, cacheRead: Int64 = 0) -> [Event] {
        [Event(name: "message_delta", data: [
            "type": "message_delta", "delta": ["stop_reason": .string(reason), "stop_sequence": nil],
            "usage": ["output_tokens": .int(output), "input_tokens": .int(input),
                      "cache_read_input_tokens": .int(cacheRead), "cache_creation_input_tokens": 0],
        ]), Event(name: "message_stop", data: ["type": "message_stop"])]
    }

    private func error(_ type: String, _ message: String) -> Event {
        Event(name: "error", data: ["type": "error", "error": ["type": .string(type), "message": .string(message)]])
    }

    private func toolBlock(_ id: String, _ name: String) -> JSONValue {
        ["type": "tool_use", "id": .string(id), "name": .string(name), "input": [:]]
    }

    private let textBlock: JSONValue = ["type": "text", "text": ""]
    private let thinkingBlock: JSONValue = ["type": "thinking", "thinking": "", "signature": ""]

    // MARK: Content

    func testTextStreamBecomesAnthropicEventsWithMappedUsage() {
        var t = transcoder()
        let out = run(&t, [
            sse(chunk([["text": "Hel"]], usage: ["promptTokenCount": 120, "cachedContentTokenCount": 20,
                                                 "totalTokenCount": 120])),
            sse(chunk([["text": "lo"]], finish: "STOP",
                      usage: ["promptTokenCount": 120, "cachedContentTokenCount": 20, "candidatesTokenCount": 5,
                              "thoughtsTokenCount": 7, "totalTokenCount": 132])),
        ])
        assertEvents(events(out), [
            start(input: 100, cacheRead: 20), blockStart(0, textBlock),
            delta(0, ["type": "text_delta", "text": "Hel"]), delta(0, ["type": "text_delta", "text": "lo"]),
            blockStop(0),
        ] + end("end_turn", input: 100, output: 12, cacheRead: 20))
    }

    func testThoughtThenTextClosesTheThinkingBlockWithAPrefixedSignature() {
        var t = transcoder()
        let out = run(&t, [
            sse(chunk([["text": "Let me think", "thought": true]])),
            sse(chunk([["text": "Answer", "thoughtSignature": "U0lHMQ=="]], finish: "STOP")),
        ])
        let signature = GeminiThoughtSignature.encode("U0lHMQ==", backend: .apiKey)!
        assertEvents(events(out), [
            start(), blockStart(0, thinkingBlock), delta(0, ["type": "thinking_delta", "thinking": "Let me think"]),
            delta(0, ["type": "signature_delta", "signature": .string(signature)]), blockStop(0),
            blockStart(1, textBlock), delta(1, ["type": "text_delta", "text": "Answer"]), blockStop(1),
        ] + end("end_turn"))
    }

    func testThoughtWithoutAnySignatureClosesWithTheUnsignedMarker() {
        var t = transcoder()
        let out = run(&t, [sse(chunk([["text": "hmm", "thought": true], ["text": "ok"]], finish: "STOP"))])
        assertEvents(events(out), [
            start(), blockStart(0, thinkingBlock), delta(0, ["type": "thinking_delta", "thinking": "hmm"]),
            delta(0, ["type": "signature_delta", "signature": .string(GeminiThoughtSignature.unsigned)]),
            blockStop(0), blockStart(1, textBlock), delta(1, ["type": "text_delta", "text": "ok"]), blockStop(1),
        ] + end("end_turn"))
    }

    func testThoughtOpenAtTheEndOfTheStreamClosesWithTheUnsignedMarker() {
        var t = transcoder()
        let out = run(&t, [sse(chunk([["text": "hmm", "thought": true]], finish: "STOP"))])
        let got = events(out)
        XCTAssertEqual(got[3], delta(0, ["type": "signature_delta",
                                         "signature": .string(GeminiThoughtSignature.unsigned)]))
        XCTAssertEqual(got[4], blockStop(0))
    }

    func testImplausibleSignatureFallsBackToTheUnsignedMarker() {
        var t = transcoder()
        let out = run(&t, [sse(chunk([["text": "hmm", "thought": true],
                                      ["text": "ok", "thoughtSignature": "not a signature!"]], finish: "STOP"))])
        XCTAssertEqual(events(out)[3], delta(0, ["type": "signature_delta",
                                                 "signature": .string(GeminiThoughtSignature.unsigned)]))
    }

    /// The marker must carry the shared prefix (so the Claude adapter strips it) and must never
    /// decode to a Gemini signature on either backend (so it is never sent back to Google).
    func testUnsignedMarkerIsPrefixedAndDecodesToNothing() {
        XCTAssertTrue(GeminiThoughtSignature.unsigned.hasPrefix(ClaudeAdapter.foreignSignaturePrefix))
        XCTAssertTrue(GeminiThoughtSignature.unsigned.hasPrefix(GeminiThoughtSignature.prefix))
        XCTAssertNil(GeminiThoughtSignature.decode(GeminiThoughtSignature.unsigned, backend: .apiKey))
        XCTAssertNil(GeminiThoughtSignature.decode(GeminiThoughtSignature.unsigned, backend: .codeAssist))
        XCTAssertNil(OpenAIReasoningSignature.decode(GeminiThoughtSignature.unsigned, backend: .apiKey))
    }

    /// Replayed to Gemini, an unsigned thinking block contributes no signature, so the call after
    /// it gets the Gemini CLI's sentinel exactly as if the thinking block were absent.
    func testUnsignedThinkingReplayedToGeminiGivesTheCallTheSentinel() throws {
        let json: JSONValue = [
            "model": "claude-sonnet-4-5", "max_tokens": 1024,
            "messages": [
                ["role": "user", "content": "hi"],
                ["role": "assistant", "content": [
                    ["type": "thinking", "thinking": "plan", "signature": .string(GeminiThoughtSignature.unsigned)],
                    ["type": "tool_use", "id": "c1", "name": "Read", "input": ["path": "a"]],
                ]],
                ["role": "user", "content": [["type": "tool_result", "tool_use_id": "c1", "content": "x"]]],
            ],
        ]
        let request = try AnthropicRequest.parse(json.serialized())
        for backend in [GeminiBackend.apiKey, .codeAssist] {
            let body = JSONValue.object(GeminiRequest.body(request, model: "gemini-2.5-pro", backend: backend,
                                                           names: GeminiToolNames(request: request)))
            let parts = body["contents"]?[1]?["parts"]?.asArray ?? []
            XCTAssertEqual(parts.count, 1)
            XCTAssertEqual(parts.first?["thoughtSignature"], .string(GeminiThoughtSignature.skipValidator))
        }
    }

    func testSingleFunctionCallKeepsItsIdAndRemembersItsSignature() {
        let cache = GeminiSignatureCache()
        var t = transcoder(cache: cache)
        let part: JSONValue = ["functionCall": ["name": "Bash", "args": ["command": "ls -la"], "id": "call_1"],
                               "thoughtSignature": "Q0FMTA=="]
        let out = run(&t, [sse(chunk([part], finish: "STOP"))])
        assertEvents(events(out), [
            start(), blockStart(0, toolBlock("call_1", "Bash")),
            delta(0, ["type": "input_json_delta", "partial_json": ""]),
            delta(0, ["type": "input_json_delta", "partial_json": #"{"command":"ls -la"}"#]), blockStop(0),
        ] + end("tool_use"))
        XCTAssertEqual(cache.signature(for: "call_1", backend: .apiKey), "Q0FMTA==")
        XCTAssertNil(cache.signature(for: "call_1", backend: .codeAssist))
    }

    func testParallelCallsWithoutIdsGetDeterministicIdsInOrder() {
        var t = transcoder()
        let out = run(&t, [sse(chunk([
            ["functionCall": ["name": "Glob", "args": ["pattern": "*.swift"]], "thoughtSignature": "QQ=="],
            ["functionCall": ["name": "Grep", "args": [:]]],
        ], finish: "STOP"))])
        let first = "toolu_" + AnthropicStreamWriter.token("resp-1:0")
        let second = "toolu_" + AnthropicStreamWriter.token("resp-1:1")
        XCTAssertEqual(first.count, 30)
        assertEvents(events(out), [
            start(), blockStart(0, toolBlock(first, "Glob")),
            delta(0, ["type": "input_json_delta", "partial_json": ""]),
            delta(0, ["type": "input_json_delta", "partial_json": #"{"pattern":"*.swift"}"#]), blockStop(0),
            blockStart(1, toolBlock(second, "Grep")), delta(1, ["type": "input_json_delta", "partial_json": ""]),
            delta(1, ["type": "input_json_delta", "partial_json": "{}"]), blockStop(1),
        ] + end("tool_use"))
    }

    func testThoughtFollowedByCallCarriesTheCallSignatureOnTheThinkingBlock() {
        let cache = GeminiSignatureCache()
        var t = transcoder(backend: .codeAssist, cache: cache)
        let out = run(&t, [sse(chunk([
            ["text": "plan", "thought": true],
            ["functionCall": ["name": "Read", "args": ["path": "a"], "id": "c1"], "thoughtSignature": "U0lH"],
        ], finish: "STOP"))])
        let got = events(out)
        let encoded = GeminiThoughtSignature.encode("U0lH", backend: .codeAssist)!
        XCTAssertEqual(got[3], delta(0, ["type": "signature_delta", "signature": .string(encoded)]))
        XCTAssertEqual(cache.signature(for: "c1", backend: .codeAssist), "U0lH")
    }

    func testUnsafeCallIdsAreReplacedAndMappedNamesAreMappedBack() {
        let original = "mcp__my server__run"
        let names = GeminiToolNames([original])
        var t = transcoder(names: names)
        let part: JSONValue = ["functionCall": ["name": .string(names.gemini(original)), "args": [:],
                                                "id": "id with spaces\n"]]
        let got = events(run(&t, [sse(chunk([part], finish: "STOP"))]))
        XCTAssertEqual(got[1], blockStart(0, toolBlock("toolu_" + AnthropicStreamWriter.token("resp-1:0"), original)))
    }

    func testCodeAssistWrappedChunksAreUnwrapped() {
        var t = transcoder(backend: .codeAssist)
        let wrapped: JSONValue = ["response": ["candidates": [["content": ["role": "model", "parts": [["text": "hi"]]],
                                                               "finishReason": "STOP"]],
                                               "usageMetadata": ["promptTokenCount": 10, "candidatesTokenCount": 2],
                                               "modelVersion": "gemini-2.5-pro"],
                                  "traceId": "abc123"]
        let out = run(&t, [sse(wrapped)])
        assertEvents(events(out), [
            start(input: 10), blockStart(0, textBlock), delta(0, ["type": "text_delta", "text": "hi"]), blockStop(0),
        ] + end("end_turn", input: 10, output: 2))
    }

    func testCodeAssistCallIdsDeriveFromTheTraceId() {
        var t = transcoder(backend: .codeAssist)
        let wrapped: JSONValue = ["response": ["candidates": [["content": ["role": "model", "parts": [
            ["functionCall": ["name": "Bash", "args": [:]]]]], "finishReason": "STOP"]]], "traceId": "trace9"]
        let got = events(run(&t, [sse(wrapped)]))
        XCTAssertEqual(got[1], blockStart(0, toolBlock("toolu_" + AnthropicStreamWriter.token("trace9:0"), "Bash")))
    }

    func testChunksSplitAtAnyByteBoundaryGiveTheSameOutput() {
        var whole = Data()
        whole += sse(chunk([["text": "Thinking é 🙂", "thought": true]], usage: ["promptTokenCount": 3]))
        whole += sse(chunk([["text": "Héllo wörld 🙂", "thoughtSignature": "QUJD"]]))
        whole += sse(chunk([["functionCall": ["name": "Bash", "args": ["c": "ü"], "id": "c1"]]], finish: "STOP",
                           usage: ["promptTokenCount": 3, "candidatesTokenCount": 9]))
        var reference = transcoder()
        let expected = run(&reference, [whole])
        XCTAssertFalse(expected.isEmpty)
        for cut in 1..<whole.count {
            var t = transcoder()
            let got = run(&t, [whole.prefix(cut), whole.suffix(from: cut)])
            XCTAssertEqual(got, expected, "split at \(cut)")
        }
        var bytewise = transcoder()
        XCTAssertEqual(run(&bytewise, whole.map { Data([$0]) }), expected)
    }

    func testLastEventWithoutATrailingBlankLineIsStillRead() {
        var t = transcoder()
        let raw = Data(("data: " + chunk([["text": "end"]], finish: "STOP").serializedString()).utf8)
        let got = events(run(&t, [raw]))
        XCTAssertEqual(got.last?.name, "message_stop")
    }

    func testMalformedEventsAreSkipped() {
        var t = transcoder()
        let out = run(&t, [Data("data: {not json\n\n".utf8), Data("data: [1,2]\n\n".utf8), Data(": comment\n\n".utf8),
                           sse(chunk([["text": "ok"]], finish: "STOP"))])
        assertEvents(events(out), [
            start(), blockStart(0, textBlock), delta(0, ["type": "text_delta", "text": "ok"]), blockStop(0),
        ] + end("end_turn"))
    }

    // MARK: Endings

    func testMaxTokensFinishMapsToMaxTokens() {
        var t = transcoder()
        let got = events(run(&t, [sse(chunk([["text": "cut"]], finish: "MAX_TOKENS"))]))
        XCTAssertEqual(got.suffix(2), ArraySlice(end("max_tokens")))
    }

    func testSafetyStopsBecomeARefusalWithANote() {
        for reason in ["SAFETY", "RECITATION", "PROHIBITED_CONTENT", "BLOCKLIST", "SPII"] {
            var t = transcoder()
            let got = events(run(&t, [sse(chunk([["text": "partial"]], finish: reason))]))
            XCTAssertEqual(got.suffix(2), ArraySlice(end("refusal")), reason)
            let note = got.compactMap { $0.data["delta"]?["text"]?.asString }.last ?? ""
            XCTAssertTrue(note.contains("Gemini stopped this reply"), reason)
        }
    }

    func testMalformedFunctionCallFailsTheStream() {
        var t = transcoder()
        let got = events(run(&t, [sse(chunk([], finish: "MALFORMED_FUNCTION_CALL"))]))
        XCTAssertEqual(got, [error("api_error", "Gemini ended the reply early: malformed function call.")])
    }

    func testUnknownFinishReasonEndsTheTurn() {
        var t = transcoder()
        let got = events(run(&t, [sse(chunk([["text": "x"]], finish: "SOMETHING_NEW"))]))
        XCTAssertEqual(got.suffix(2), ArraySlice(end("end_turn")))
    }

    func testStreamEndingWithoutAFinishReasonFails() {
        var t = transcoder()
        let got = events(run(&t, [sse(chunk([["text": "half"]]))]))
        XCTAssertEqual(got.last, error("api_error", "Gemini ended the reply before finishing it."))
        XCTAssertFalse(got.contains { $0.name == "message_stop" })
    }

    func testEmptyStreamFails() {
        var t = transcoder()
        XCTAssertEqual(events(t.finish()), [error("api_error", "Gemini ended the reply before finishing it.")])
        XCTAssertEqual(t.finish(), Data())
    }

    func testStreamOfOnlyUsageWithoutCandidatesFails() {
        var t = transcoder()
        let got = events(run(&t, [sse(["usageMetadata": ["promptTokenCount": 5]])]))
        XCTAssertEqual(got, [start(input: 5), error("api_error", "Gemini ended the reply before finishing it.")])
    }

    func testBlockedPromptFails() {
        var t = transcoder()
        let got = events(run(&t, [sse(["promptFeedback": ["blockReason": "PROHIBITED_CONTENT"],
                                        "usageMetadata": ["promptTokenCount": 7]])]))
        XCTAssertEqual(got, [start(input: 7), error("api_error", "Gemini blocked the prompt: prohibited content.")])
    }

    func testOddBlockReasonIsNotEchoed() {
        var t = transcoder()
        let got = events(run(&t, [sse(["promptFeedback": ["blockReason": "<script>"]])]))
        XCTAssertEqual(got.last, error("api_error", "Gemini blocked the prompt: an unrecognised reason."))
    }

    func testErrorPayloadMidStreamFailsAndStopsTheStream() {
        var t = transcoder()
        var out = t.feed(sse(chunk([["text": "partial"]])))
        out += t.feed(sse(["error": ["code": 429, "message": "Resource has been exhausted (e.g. check quota).",
                                     "status": "RESOURCE_EXHAUSTED"]]))
        XCTAssertEqual(t.feed(sse(chunk([["text": "more"]], finish: "STOP"))), Data())
        XCTAssertEqual(t.finish(), Data())
        let got = events(out)
        XCTAssertEqual(got.last, error("rate_limit_error", "Gemini: Resource has been exhausted (e.g. check quota)."))
        XCTAssertFalse(got.contains { $0.data["delta"]?["text"]?.asString == "more" })
    }

    func testContextLengthErrorMidStreamAsksClaudeCodeToCompact() {
        var t = transcoder()
        let message = "The input token count (1200000) exceeds the maximum number of tokens allowed (1048576)."
        let out = t.feed(sse([["error": ["code": 400, "status": "INVALID_ARGUMENT", "message": .string(message)]]]))
        let got = events(out)
        XCTAssertEqual(got.last?.data["error"]?["type"], "invalid_request_error")
        XCTAssertEqual(got.last?.data["error"]?["message"]?.asString?.hasPrefix("prompt is too long"), true)
    }

    func testUpstreamFailureEmitsAnErrorEventOnce() {
        var t = transcoder()
        var out = t.feed(sse(chunk([["text": "partial"]])))
        out += t.fail("The network connection was lost.")
        XCTAssertEqual(t.fail("again"), Data())
        XCTAssertEqual(t.finish(), Data())
        XCTAssertEqual(t.feed(sse(chunk([["text": "late"]]))), Data())
        XCTAssertEqual(events(out).last, error("api_error", "Gemini stream failed: The network connection was lost."))
    }

    func testFailureMessagesHaveCredentialsRedacted() {
        var t = transcoder()
        let got = events(t.fail("bad header Authorization: Bearer ya29.a0AfH6SMBsecret "
                                + "key=AIzaSyA1234567890abcdefghijklmnop"))
        let message = got.last?.data["error"]?["message"]?.asString ?? ""
        XCTAssertFalse(message.contains("ya29.a0AfH6SMBsecret"))
        XCTAssertFalse(message.contains("AIzaSyA1234567890abcdefghijklmnop"))
    }

    // MARK: Non-streaming

    func testNonStreamingProducesOneMessage() throws {
        var t = transcoder(streaming: false)
        var out = Data()
        out += t.feed(sse(chunk([["text": "think", "thought": true]], usage: ["promptTokenCount": 50])))
        out += t.feed(sse(chunk([["text": "Running it."],
                                 ["functionCall": ["name": "Bash", "args": ["command": "ls"], "id": "c1"],
                                  "thoughtSignature": "U0lH"]], finish: "STOP",
                                usage: ["promptTokenCount": 50, "cachedContentTokenCount": 10,
                                        "candidatesTokenCount": 4, "thoughtsTokenCount": 6])))
        XCTAssertEqual(out, Data())
        let body = try JSONValue(data: t.finish())
        XCTAssertEqual(body, [
            "id": "msg_test", "type": "message", "role": "assistant", "model": "gemini-2.5-pro",
            "content": [
                // The signature arrived on the call after the text, so the thinking block gets
                // the unsigned marker; the call's signature is remembered by id instead.
                ["type": "thinking", "thinking": "think", "signature": .string(GeminiThoughtSignature.unsigned)],
                ["type": "text", "text": "Running it."],
                ["type": "tool_use", "id": "c1", "name": "Bash", "input": ["command": "ls"]],
            ],
            "stop_reason": "tool_use", "stop_sequence": nil,
            "usage": ["input_tokens": 40, "output_tokens": 10, "cache_creation_input_tokens": 0,
                      "cache_read_input_tokens": 10],
        ])
    }

    func testNonStreamingFailureIsAnErrorBody() throws {
        var t = transcoder(streaming: false)
        _ = t.feed(sse(chunk([["text": "half"]])))
        let body = try JSONValue(data: t.finish())
        XCTAssertEqual(body["type"], "error")
        XCTAssertEqual(body["error"]?["type"], "api_error")
    }

    func testResponseHeadersFollowTheStreamingMode() {
        let streaming = transcoder(streaming: true).responseHeaders
        XCTAssertEqual(streaming["content-type"], "text/event-stream")
        XCTAssertEqual(streaming["cache-control"], "no-cache")
        let single = transcoder(streaming: false).responseHeaders
        XCTAssertEqual(single["content-type"], "application/json")
        XCTAssertEqual(single["cache-control"], "no-cache")
    }

    func testUsageNeverGoesNegative() {
        let usage = GeminiStreamTranscoder.usage(["promptTokenCount": 5, "cachedContentTokenCount": 9,
                                                  "candidatesTokenCount": -3])
        XCTAssertEqual(usage, AnthropicStreamWriter.Usage(inputTokens: 0, outputTokens: 0, cacheReadTokens: 9))
    }
}

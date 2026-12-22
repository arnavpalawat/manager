import XCTest
@testable import ManagerKit

final class OpenAIStreamTests: XCTestCase {
    private struct Event: Equatable, CustomStringConvertible {
        var name: String
        var data: JSONValue
        var description: String { "\(name) \(data.serializedString(sortedKeys: true))" }
    }

    // MARK: Fixtures (shapes and values from the live ChatGPT backend log, trimmed)

    private let reasoningID = "rs_0cc0ab424562d6d2016b2b039d973487d1a6e23db61f916c78"
    private let encrypted = "gAAAAABrKwOeYiI1j88OJdMweeM_DEgrjCuQg-iTN8tyr06O9qq75_orw6e6Otan_AuWsdsjBYRszuYdqCrt8Epk"
    private let callID = "call_c9b38e7b179246939e014af9da85340a"

    private func usage(input: Int, cached: Int = 0, output: Int, reasoning: Int = 0) -> String {
        """
        {"input_tokens":\(input),"input_tokens_details":{"cached_tokens":\(cached),"cache_write_tokens":0},\
        "output_tokens":\(output),"output_tokens_details":{"reasoning_tokens":\(reasoning)},"total_tokens":\(input + output)}
        """
    }

    private func sse(_ type: String, _ json: String) -> String {
        "event: \(type)\ndata: \(json)\n\n"
    }

    private var created: String {
        sse("response.created", #"{"type":"response.created","sequence_number":0,"response":{"id":"resp_1","object":"response","status":"in_progress","model":"gpt-5.6-luna","output":[],"usage":null}}"#)
            + sse("response.in_progress", #"{"type":"response.in_progress","sequence_number":1,"response":{"id":"resp_1","status":"in_progress"}}"#)
    }

    private func completed(_ usageJSON: String) -> String {
        sse("response.metadata", #"{"type":"response.metadata","sequence_number":90,"response_id":"resp_1","metadata":{"openai_chatgpt_moderation_metadata":{}}}"#)
            + sse("response.completed", #"{"type":"response.completed","sequence_number":99,"response":{"id":"resp_1","status":"completed","output":[],"usage":"# + usageJSON + "}}")
    }

    private func reasoningItem(summary: [String], index: Int = 0, deltas: Bool = true) -> String {
        var s = sse("response.output_item.added", """
        {"type":"response.output_item.added","sequence_number":2,"output_index":\(index),"item":{"type":"reasoning",\
        "id":"\(reasoningID)","summary":[],"content":[],"encrypted_content":"gAAAAABpartial"}}
        """)
        if deltas {
            for (n, text) in summary.enumerated() {
                s += sse("response.reasoning_summary_part.added", """
                {"type":"response.reasoning_summary_part.added","output_index":\(index),"summary_index":\(n),\
                "part":{"type":"summary_text","text":""}}
                """)
                s += sse("response.reasoning_summary_text.delta", """
                {"type":"response.reasoning_summary_text.delta","sequence_number":4,"item_id":"\(reasoningID)",\
                "output_index":\(index),"summary_index":\(n),"delta":\(JSONValue.string(text).serializedString()),\
                "obfuscation":"Y3ehcM"}
                """)
                s += sse("response.reasoning_summary_text.done", """
                {"type":"response.reasoning_summary_text.done","output_index":\(index),"summary_index":\(n),\
                "text":\(JSONValue.string(text).serializedString())}
                """)
                s += sse("response.reasoning_summary_part.done", """
                {"type":"response.reasoning_summary_part.done","output_index":\(index),"summary_index":\(n)}
                """)
            }
        }
        let parts = summary.map { #"{"type":"summary_text","text":"# + JSONValue.string($0).serializedString() + "}" }
        s += sse("response.output_item.done", """
        {"type":"response.output_item.done","sequence_number":7,"output_index":\(index),"item":{"type":"reasoning",\
        "id":"\(reasoningID)","summary":[\(parts.joined(separator: ","))],"content":[],\
        "encrypted_content":"\(encrypted)"}}
        """)
        return s
    }

    private func messageItem(_ deltas: [String], index: Int = 1, streamDeltas: Bool = true) -> String {
        let full = deltas.joined()
        var s = sse("response.output_item.added", """
        {"type":"response.output_item.added","output_index":\(index),"item":{"type":"message","id":"msg_x",\
        "role":"assistant","status":"in_progress","content":[],"phase":"final_answer"}}
        """)
        s += sse("response.content_part.added", """
        {"type":"response.content_part.added","output_index":\(index),"content_index":0,\
        "part":{"type":"output_text","text":"","annotations":[]}}
        """)
        if streamDeltas {
            for d in deltas {
                s += sse("response.output_text.delta", """
                {"type":"response.output_text.delta","item_id":"msg_x","output_index":\(index),"content_index":0,\
                "delta":\(JSONValue.string(d).serializedString()),"logprobs":[],"obfuscation":"X8EU4HOtDdBKz"}
                """)
            }
        }
        s += sse("response.output_text.done", """
        {"type":"response.output_text.done","output_index":\(index),"content_index":0,\
        "text":\(JSONValue.string(full).serializedString())}
        """)
        s += sse("response.content_part.done", #"{"type":"response.content_part.done","output_index":\#(index)}"#)
        s += sse("response.output_item.done", """
        {"type":"response.output_item.done","output_index":\(index),"item":{"type":"message","id":"msg_x",\
        "role":"assistant","status":"completed","content":[{"type":"output_text",\
        "text":\(JSONValue.string(full).serializedString()),"annotations":[],"logprobs":[]}],"phase":"final_answer"}}
        """)
        return s
    }

    private func functionCallItem(name: String = "get_time", arguments: String = "{}", index: Int = 0,
                                  deltas: [String]? = nil) -> String {
        let argsJSON = JSONValue.string(arguments).serializedString()
        var s = sse("response.output_item.added", """
        {"type":"response.output_item.added","sequence_number":2,"output_index":\(index),"item":{"type":"function_call",\
        "id":"fc_0c83","call_id":"\(callID)","name":"\(name)","arguments":"","status":"in_progress"}}
        """)
        for d in deltas ?? [arguments] {
            s += sse("response.function_call_arguments.delta", """
            {"type":"response.function_call_arguments.delta","sequence_number":3,"item_id":"fc_0c83",\
            "output_index":\(index),"delta":\(JSONValue.string(d).serializedString()),"obfuscation":"FIAgrxcn2dkOhF"}
            """)
        }
        if deltas?.isEmpty != true {
            s += sse("response.function_call_arguments.done", """
            {"type":"response.function_call_arguments.done","item_id":"fc_0c83","output_index":\(index),\
            "arguments":\(argsJSON)}
            """)
        }
        s += sse("response.output_item.done", """
        {"type":"response.output_item.done","sequence_number":5,"output_index":\(index),"item":{"type":"function_call",\
        "id":"fc_0c83","call_id":"\(callID)","name":"\(name)","arguments":\(argsJSON),"status":"completed"}}
        """)
        return s
    }

    // MARK: Helpers

    private func transcoder(streaming: Bool = true, backend: OpenAIBackend = .chatGPT,
                            names: OpenAIToolNames = OpenAIToolNames()) -> OpenAIStreamTranscoder {
        OpenAIStreamTranscoder(model: "gpt-5.6-luna", streaming: streaming, backend: backend, names: names,
                               messageID: "msg_test")
    }

    private func run(_ wire: String, chunkSize: Int? = nil, streaming: Bool = true, backend: OpenAIBackend = .chatGPT,
                     names: OpenAIToolNames = OpenAIToolNames(), finish: Bool = true) -> Data {
        var t = transcoder(streaming: streaming, backend: backend, names: names)
        var out = Data()
        let bytes = Data(wire.utf8)
        let size = chunkSize ?? max(bytes.count, 1)
        var i = 0
        while i < bytes.count {
            out += t.feed(bytes.subdata(in: i..<min(i + size, bytes.count)))
            i += size
        }
        if finish { out += t.finish() }
        return out
    }

    private func events(_ data: Data, file: StaticString = #filePath, line: UInt = #line) -> [Event] {
        var parser = SSEParser()
        return parser.feed(data).map { sse in
            guard let json = try? JSONValue(parsing: sse.data) else {
                XCTFail("payload is not JSON: \(sse.data)", file: file, line: line)
                return Event(name: sse.event ?? "", data: nil)
            }
            return Event(name: sse.event ?? "", data: json)
        }
    }

    private func assertEvents(_ got: [Event], _ expected: [Event], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(got.count, expected.count, "\(got)", file: file, line: line)
        for (n, (g, e)) in zip(got, expected).enumerated() {
            XCTAssertEqual(g, e, "event \(n)", file: file, line: line)
        }
    }

    private var start: Event {
        Event(name: "message_start", data: [
            "type": "message_start",
            "message": ["id": "msg_test", "type": "message", "role": "assistant", "model": "gpt-5.6-luna",
                        "content": [], "stop_reason": nil, "stop_sequence": nil,
                        "usage": ["input_tokens": 0, "output_tokens": 0, "cache_creation_input_tokens": 0,
                                  "cache_read_input_tokens": 0]],
        ])
    }

    private func blockStart(_ index: Int64, _ block: JSONValue) -> Event {
        Event(name: "content_block_start",
              data: ["type": "content_block_start", "index": .int(index), "content_block": block])
    }

    private func delta(_ index: Int64, _ body: JSONValue) -> Event {
        Event(name: "content_block_delta", data: ["type": "content_block_delta", "index": .int(index), "delta": body])
    }

    private func stop(_ index: Int64) -> Event {
        Event(name: "content_block_stop", data: ["type": "content_block_stop", "index": .int(index)])
    }

    private func end(_ reason: String, input: Int64, output: Int64, cacheRead: Int64 = 0) -> [Event] {
        [Event(name: "message_delta", data: [
            "type": "message_delta", "delta": ["stop_reason": .string(reason), "stop_sequence": nil],
            "usage": ["output_tokens": .int(output), "input_tokens": .int(input),
                      "cache_read_input_tokens": .int(cacheRead), "cache_creation_input_tokens": 0],
        ]), Event(name: "message_stop", data: ["type": "message_stop"])]
    }

    private func errorEvent(_ type: String, _ message: String) -> Event {
        Event(name: "error", data: ["type": "error", "error": ["type": .string(type), "message": .string(message)]])
    }

    private let thinkingBlock: JSONValue = ["type": "thinking", "thinking": "", "signature": ""]
    private let textBlock: JSONValue = ["type": "text", "text": ""]
    private func text(_ s: String) -> JSONValue { ["type": "text_delta", "text": .string(s)] }
    private func thought(_ s: String) -> JSONValue { ["type": "thinking_delta", "thinking": .string(s)] }
    private func args(_ s: String) -> JSONValue { ["type": "input_json_delta", "partial_json": .string(s)] }
    private func toolBlock(_ name: String = "get_time") -> JSONValue {
        ["type": "tool_use", "id": .string(callID), "name": .string(name), "input": [:]]
    }

    private var expectedSignature: String {
        OpenAIReasoningSignature.encode(.init(id: reasoningID, encryptedContent: encrypted), backend: .chatGPT)!
    }

    private func signature(_ s: String) -> JSONValue { ["type": "signature_delta", "signature": .string(s)] }

    // MARK: Observed sequences

    func testReasoningThenTextSequenceMatchesAnthropicEventByEvent() {
        let wire = created + reasoningItem(summary: ["**Providing single lowercase word answer**"])
            + messageItem(["par", "is"]) + completed(usage(input: 39, output: 23, reasoning: 15))
        assertEvents(events(run(wire)), [
            start,
            blockStart(0, thinkingBlock), delta(0, thought("**Providing single lowercase word answer**")),
            delta(0, signature(expectedSignature)), stop(0),
            blockStart(1, textBlock), delta(1, text("par")), delta(1, text("is")), stop(1),
        ] + end("end_turn", input: 39, output: 23))
    }

    func testToolCallSequenceMatchesAnthropicEventByEvent() {
        let wire = created + functionCallItem() + completed(usage(input: 137, output: 14))
        assertEvents(events(run(wire)), [
            start, blockStart(0, toolBlock()), delta(0, args("")), delta(0, args("{}")), stop(0),
        ] + end("tool_use", input: 137, output: 14))
    }

    func testTextOnlySequenceMatchesAnthropicEventByEvent() {
        let wire = created + messageItem(["The", " time", " returned was **12:34 UTC**."], index: 0)
            + completed(usage(input: 88, output: 15))
        assertEvents(events(run(wire)), [
            start, blockStart(0, textBlock), delta(0, text("The")), delta(0, text(" time")),
            delta(0, text(" returned was **12:34 UTC**.")), stop(0),
        ] + end("end_turn", input: 88, output: 15))
    }

    func testReasoningToolCallAndTextInOneReply() {
        let wire = created + reasoningItem(summary: ["Plan"]) + messageItem(["Checking."], index: 1)
            + functionCallItem(arguments: #"{"tz":"UTC"}"#, index: 2, deltas: [#"{"tz""#, #":"UTC"}"#])
            + completed(usage(input: 100, cached: 60, output: 40, reasoning: 20))
        assertEvents(events(run(wire)), [
            start,
            blockStart(0, thinkingBlock), delta(0, thought("Plan")), delta(0, signature(expectedSignature)), stop(0),
            blockStart(1, textBlock), delta(1, text("Checking.")), stop(1),
            blockStart(2, toolBlock()), delta(2, args("")), delta(2, args(#"{"tz""#)), delta(2, args(#":"UTC"}"#)),
            stop(2),
        ] + end("tool_use", input: 40, output: 40, cacheRead: 60))
    }

    func testSummaryPartsAreSeparatedByABlankLine() {
        let wire = created + reasoningItem(summary: ["First", "Second"]) + completed(usage(input: 1, output: 1))
        let got = events(run(wire))
        XCTAssertEqual(Array(got[1...4]), [blockStart(0, thinkingBlock), delta(0, thought("First")),
                                           delta(0, thought("\n\n")), delta(0, thought("Second"))])
    }

    func testEmptySummaryStillEmitsASignedThinkingBlock() {
        let wire = created + reasoningItem(summary: []) + messageItem(["ok"]) + completed(usage(input: 1, output: 1))
        assertEvents(Array(events(run(wire)).prefix(4)), [
            start, blockStart(0, thinkingBlock), delta(0, signature(expectedSignature)), stop(0),
        ])
    }

    func testReasoningWithoutDeltasUsesTheFinishedItemSummary() {
        let wire = created + reasoningItem(summary: ["A", "B"], deltas: false) + completed(usage(input: 1, output: 1))
        assertEvents(Array(events(run(wire)).prefix(5)), [
            start, blockStart(0, thinkingBlock), delta(0, thought("A\n\nB")), delta(0, signature(expectedSignature)),
            stop(0),
        ])
    }

    func testSignatureRecordsTheBackend() {
        let wire = created + reasoningItem(summary: ["x"]) + completed(usage(input: 1, output: 1))
        let sig = events(run(wire, backend: .apiKey)).compactMap { $0.data["delta"]?["signature"]?.asString }.first
        XCTAssertNotNil(sig.flatMap { OpenAIReasoningSignature.decode($0, backend: .apiKey) })
        XCTAssertNil(sig.flatMap { OpenAIReasoningSignature.decode($0, backend: .chatGPT) })
    }

    // MARK: Robustness

    func testArgumentsArrivingOnlyInOutputItemDoneAreWritten() {
        let wire = created + functionCallItem(arguments: #"{"a":1}"#, deltas: []) + completed(usage(input: 1, output: 1))
        assertEvents(events(run(wire)), [
            start, blockStart(0, toolBlock()), delta(0, args("")), delta(0, args(#"{"a":1}"#)), stop(0),
        ] + end("tool_use", input: 1, output: 1))
    }

    func testMappedToolNamesAreMappedBackInTheReply() {
        let long = "mcp__some_really_long_server_name__and_an_even_longer_tool_name_that_overflows"
        let names = OpenAIToolNames(names: [long])
        let vendor = names.vendor(long)
        XCTAssertNotEqual(vendor, long)
        let wire = created + functionCallItem(name: vendor) + completed(usage(input: 1, output: 1))
        XCTAssertEqual(events(run(wire, names: names))[1], blockStart(0, toolBlock(long)))
    }

    func testUnknownEventsAndFieldsAreIgnored() {
        let noise = sse("response.metadata", #"{"type":"response.metadata","metadata":{"x":1}}"#)
            + sse("codex.rate_limits", #"{"type":"codex.rate_limits","primary":{"used_percent":3}}"#)
            + sse("response.web_search_call.searching", #"{"type":"response.web_search_call.searching"}"#)
            + "data: not json\n\n" + "data: [1,2]\n\n" + ": keep-alive\n\n"
            + sse("response.output_item.added", #"{"type":"response.output_item.added","output_index":5,"item":{"type":"web_search_call"}}"#)
        let plain = created + messageItem(["hi"], index: 0) + completed(usage(input: 2, output: 1))
        let noisy = created + noise + messageItem(["hi"], index: 0) + noise + completed(usage(input: 2, output: 1))
        XCTAssertEqual(events(run(noisy)), events(run(plain)))
    }

    func testEventTypeComesFromTheJSONNotTheSSEName() {
        let wire = created.replacingOccurrences(of: "event: response.created", with: "event: other")
            + "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"x\"}\n\n"
            + completed(usage(input: 1, output: 1))
        XCTAssertEqual(events(run(wire))[2], delta(0, text("x")))
    }

    func testSplittingAtEveryByteGivesTheSameOutput() {
        let wire = created + reasoningItem(summary: ["Pläne ✓"]) + messageItem(["héllo", " 🌍"])
            + functionCallItem(arguments: #"{"q":"ü"}"#, index: 2, deltas: [#"{"q":"#, #""ü"}"#])
            + completed(usage(input: 5, output: 5))
        let whole = run(wire)
        for size in [1, 2, 3, 7, 64] {
            XCTAssertEqual(run(wire, chunkSize: size), whole, "chunk size \(size)")
        }
    }

    func testFinalEventWithoutTrailingBlankLineStillCompletes() {
        var wire = created + messageItem(["ok"], index: 0) + completed(usage(input: 1, output: 1))
        wire.removeLast(2)
        XCTAssertEqual(events(run(wire)).last, Event(name: "message_stop", data: ["type": "message_stop"]))
    }

    func testCachedTokensAreSubtractedFromInput() {
        let u = OpenAIStreamTranscoder.usage(try? JSONValue(parsing: usage(input: 1000, cached: 800, output: 50)))
        XCTAssertEqual(u, AnthropicStreamWriter.Usage(inputTokens: 200, outputTokens: 50, cacheReadTokens: 800))
        let hostile = OpenAIStreamTranscoder.usage(["input_tokens": 10, "input_tokens_details": ["cached_tokens": 99],
                                                    "output_tokens": -4])
        XCTAssertEqual(hostile, AnthropicStreamWriter.Usage(inputTokens: 0, outputTokens: 0, cacheReadTokens: 10))
        XCTAssertEqual(OpenAIStreamTranscoder.usage(nil), AnthropicStreamWriter.Usage())
    }

    func testInvalidCallIDIsReplacedByAWriterID() {
        let wire = created + functionCallItem().replacingOccurrences(of: callID, with: "call id/with spaces")
            + completed(usage(input: 1, output: 1))
        let id = events(run(wire))[1].data["content_block"]?["id"]?.asString ?? ""
        XCTAssertTrue(id.hasPrefix("toolu_"), id)
    }

    // MARK: Endings

    func testIncompleteForMaxOutputTokensStopsWithMaxTokens() {
        let wire = created + messageItem(["partial"], index: 0) + sse("response.incomplete", """
        {"type":"response.incomplete","response":{"status":"incomplete",\
        "incomplete_details":{"reason":"max_output_tokens"},"usage":\(usage(input: 3, output: 9))}}
        """)
        XCTAssertEqual(Array(events(run(wire)).suffix(2)), end("max_tokens", input: 3, output: 9))
    }

    func testIncompleteForContentFilterStopsWithRefusal() {
        let wire = created + sse("response.incomplete", """
        {"type":"response.incomplete","response":{"incomplete_details":{"reason":"content_filter"},"usage":null}}
        """)
        XCTAssertEqual(Array(events(run(wire)).suffix(2)), end("refusal", input: 0, output: 0))
    }

    func testFailedResponseMapsEachErrorCode() {
        let cases: [(String, String, String)] = [
            ("rate_limit_exceeded", "Rate limit reached for gpt-5.1 in organization org-AAA on tokens per min.",
             "rate_limit_error"),
            ("slow_down", "Slow down.", "rate_limit_error"),
            ("server_is_overloaded", "Overloaded.", "overloaded_error"),
            ("context_length_exceeded", "Your input exceeds the context window of this model.", "invalid_request_error"),
            ("unknown_error", "Something broke.", "api_error"),
        ]
        for (code, message, type) in cases {
            let wire = created + sse("response.failed", """
            {"type":"response.failed","response":{"status":"failed","error":{"code":"\(code)","message":"\(message)"}}}
            """) + messageItem(["ignored after failure"], index: 0)
            let got = events(run(wire))
            XCTAssertEqual(got.count, 2, code)
            XCTAssertEqual(got.last?.data["error"]?["type"]?.asString, type, code)
            let shown = got.last?.data["error"]?["message"]?.asString ?? ""
            XCTAssertFalse(shown.contains("org-AAA"), shown)
            if code == "context_length_exceeded" { XCTAssertTrue(shown.hasPrefix("prompt is too long"), shown) }
        }
    }

    func testErrorEventFailsTheStreamInEitherShape() {
        let flat = created + sse("error", #"{"type":"error","code":"rate_limit_exceeded","message":"slow","param":null}"#)
        XCTAssertEqual(events(run(flat)).last?.data["error"]?["type"]?.asString, "rate_limit_error")
        let nested = created + sse("error", #"{"type":"error","error":{"code":"server_is_overloaded","message":"busy"}}"#)
        XCTAssertEqual(events(run(nested)).last?.data["error"]?["type"]?.asString, "overloaded_error")
    }

    func testStreamEndingWithoutCompletionFailsWithApiError() {
        let wire = created + messageItem(["half"], index: 0)
        let got = events(run(wire))
        XCTAssertEqual(got.last, errorEvent("api_error", "The OpenAI stream ended before the response completed."))
        XCTAssertEqual(got.filter { $0.name == "message_stop" }.count, 0)
    }

    func testTransportFailureMidStreamIsSanitised() {
        var t = transcoder()
        _ = t.feed(Data(created.utf8))
        let got = events(t.fail("connection reset by peer for sk-abcdefghijklmnop"))
        XCTAssertEqual(got.last?.data["error"]?["type"]?.asString, "api_error")
        XCTAssertFalse(got.last?.data["error"]?["message"]?.asString?.contains("sk-abc") ?? true)
        XCTAssertEqual(t.finish(), Data(), "nothing may follow a failure")
    }

    // MARK: Non-streaming

    func testNonStreamingReplyIsOneAnthropicMessage() throws {
        let wire = created + reasoningItem(summary: ["Plan"]) + messageItem(["Hello"])
            + functionCallItem(arguments: #"{"a":1}"#, index: 2) + completed(usage(input: 10, cached: 4, output: 7))
        let body = try JSONValue(data: run(wire, streaming: false))
        XCTAssertEqual(body, [
            "id": "msg_test", "type": "message", "role": "assistant", "model": "gpt-5.6-luna",
            "content": [
                ["type": "thinking", "thinking": "Plan", "signature": .string(expectedSignature)],
                ["type": "text", "text": "Hello"],
                ["type": "tool_use", "id": .string(callID), "name": "get_time", "input": ["a": 1]],
            ],
            "stop_reason": "tool_use", "stop_sequence": nil,
            "usage": ["input_tokens": 6, "output_tokens": 7, "cache_creation_input_tokens": 0,
                      "cache_read_input_tokens": 4],
        ])
    }

    func testNonStreamingMessageWithoutDeltasUsesTheFinishedItem() throws {
        let wire = created + messageItem(["whole"], index: 0, streamDeltas: false) + completed(usage(input: 1, output: 1))
        let body = try JSONValue(data: run(wire, streaming: false))
        XCTAssertEqual(body["content"], [["type": "text", "text": "whole"]])
    }

    func testResponseHeadersAlwaysDisableCaching() {
        XCTAssertEqual(transcoder().responseHeaders["content-type"], "text/event-stream")
        XCTAssertEqual(transcoder().responseHeaders["cache-control"], "no-cache")
        XCTAssertEqual(transcoder(streaming: false).responseHeaders["content-type"], "application/json")
        XCTAssertEqual(transcoder(streaming: false).responseHeaders["cache-control"], "no-cache")
    }
}

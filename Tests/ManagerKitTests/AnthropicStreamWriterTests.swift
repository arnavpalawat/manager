import XCTest
@testable import ManagerKit

final class AnthropicStreamWriterTests: XCTestCase {
    private typealias Writer = AnthropicStreamWriter

    private struct Event: Equatable, CustomStringConvertible {
        var name: String
        var data: JSONValue
        var description: String { "\(name) \(data.serializedString(sortedKeys: true))" }
    }

    // MARK: Helpers

    private func writer(streaming: Bool) -> Writer {
        Writer(model: "gpt-5", messageID: "msg_test", streaming: streaming)
    }

    /// Splits the wire bytes with the real SSE parser and decodes every payload.
    private func events(_ chunks: [Data], file: StaticString = #filePath, line: UInt = #line) -> [Event] {
        var parser = SSEParser()
        var all = Data()
        chunks.forEach { all.append($0) }
        return parser.feed(all).map { sse in
            guard let data = try? JSONValue(parsing: sse.data) else {
                XCTFail("payload is not JSON: \(sse.data)", file: file, line: line)
                return Event(name: sse.event ?? "", data: nil)
            }
            XCTAssertEqual(data["type"]?.asString, sse.event, "event name must match payload type",
                           file: file, line: line)
            return Event(name: sse.event ?? "", data: data)
        }
    }

    private func assertEvents(_ got: [Event], _ expected: [Event], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(got.count, expected.count, "\(got)", file: file, line: line)
        for (n, (g, e)) in zip(got, expected).enumerated() {
            XCTAssertEqual(g, e, "event \(n)", file: file, line: line)
        }
    }

    private func messageStart(input: Int64 = 0, cacheRead: Int64 = 0) -> Event {
        Event(name: "message_start", data: [
            "type": "message_start",
            "message": ["id": "msg_test", "type": "message", "role": "assistant", "model": "gpt-5", "content": [],
                        "stop_reason": nil, "stop_sequence": nil,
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

    private func messageEnd(_ reason: String, input: Int64 = 0, output: Int64 = 0, cacheRead: Int64 = 0,
                            cacheCreation: Int64 = 0) -> [Event] {
        [Event(name: "message_delta", data: [
            "type": "message_delta", "delta": ["stop_reason": .string(reason), "stop_sequence": nil],
            "usage": ["output_tokens": .int(output), "input_tokens": .int(input),
                      "cache_read_input_tokens": .int(cacheRead), "cache_creation_input_tokens": .int(cacheCreation)],
        ]), Event(name: "message_stop", data: ["type": "message_stop"])]
    }

    private let textBlock: JSONValue = ["type": "text", "text": ""]
    private let thinkingBlock: JSONValue = ["type": "thinking", "thinking": "", "signature": ""]

    private func text(_ s: String) -> JSONValue { ["type": "text_delta", "text": .string(s)] }
    private func thought(_ s: String) -> JSONValue { ["type": "thinking_delta", "thinking": .string(s)] }
    private func signature(_ s: String) -> JSONValue { ["type": "signature_delta", "signature": .string(s)] }
    private func args(_ s: String) -> JSONValue { ["type": "input_json_delta", "partial_json": .string(s)] }
    private func toolBlock(_ id: String, _ name: String) -> JSONValue {
        ["type": "tool_use", "id": .string(id), "name": .string(name), "input": [:]]
    }

    private func message(_ content: [JSONValue], stop: String, input: Int64 = 0, output: Int64 = 0,
                         cacheRead: Int64 = 0) -> JSONValue {
        ["id": "msg_test", "type": "message", "role": "assistant", "model": "gpt-5", "content": .array(content),
         "stop_reason": .string(stop), "stop_sequence": nil,
         "usage": ["input_tokens": .int(input), "output_tokens": .int(output), "cache_creation_input_tokens": 0,
                   "cache_read_input_tokens": .int(cacheRead)]]
    }

    // MARK: Scenarios (each runs in both modes)

    private func textOnly(_ w: inout Writer) -> [Data] {
        [w.start(inputTokens: 10, cacheReadTokens: 5), w.text("Hel"), w.text(""), w.text("lo"),
         w.finish(stopReason: .endTurn, usage: .init(inputTokens: 10, outputTokens: 7, cacheReadTokens: 5))]
    }

    private func thinkingThenText(_ w: inout Writer) -> [Data] {
        [w.start(inputTokens: 3), w.thinking("Let me "), w.thinking("think."), w.thinkingSignature("sig=="),
         w.text("Answer"), w.finish(stopReason: .maxTokens, usage: .init(inputTokens: 3, outputTokens: 9))]
    }

    private func textThenTwoTools(_ w: inout Writer) -> [Data] {
        [w.text("Reading."),
         w.toolUseStart(id: "call_1", name: "Read"), w.toolUseArguments(#"{"file_"#), w.toolUseArguments(""),
         w.toolUseArguments(#"path":"/a"}"#),
         w.toolUseStart(id: "call_2", name: "Grep"), w.toolUseArguments(#"{"pattern":"x"}"#), w.toolUseEnd(),
         w.finish(stopReason: .endTurn, usage: .init(outputTokens: 20))]
    }

    func testTextOnlyStream() {
        var w = writer(streaming: true)
        assertEvents(events(textOnly(&w)), [
            messageStart(input: 10, cacheRead: 5),
            blockStart(0, textBlock), delta(0, text("Hel")), delta(0, text("lo")), blockStop(0),
        ] + messageEnd("end_turn", input: 10, output: 7, cacheRead: 5))
        XCTAssertTrue(w.isFinished)
    }

    func testTextOnlyMessage() throws {
        var w = writer(streaming: false)
        let chunks = textOnly(&w)
        XCTAssertTrue(chunks.dropLast().allSatisfy(\.isEmpty))
        XCTAssertEqual(try JSONValue(data: chunks.last ?? Data()),
                       message([["type": "text", "text": "Hello"]], stop: "end_turn",
                               input: 10, output: 7, cacheRead: 5))
    }

    func testThinkingThenTextStream() {
        var w = writer(streaming: true)
        assertEvents(events(thinkingThenText(&w)), [
            messageStart(input: 3),
            blockStart(0, thinkingBlock), delta(0, thought("Let me ")), delta(0, thought("think.")),
            delta(0, signature("sig==")), blockStop(0),
            blockStart(1, textBlock), delta(1, text("Answer")), blockStop(1),
        ] + messageEnd("max_tokens", input: 3, output: 9))
    }

    func testThinkingThenTextMessage() throws {
        var w = writer(streaming: false)
        let body = thinkingThenText(&w).last ?? Data()
        XCTAssertEqual(try JSONValue(data: body), message([
            ["type": "thinking", "thinking": "Let me think.", "signature": "sig=="],
            ["type": "text", "text": "Answer"],
        ], stop: "max_tokens", input: 3, output: 9))
    }

    func testTextThenTwoToolCallsStream() {
        var w = writer(streaming: true)
        assertEvents(events(textThenTwoTools(&w)), [
            messageStart(),
            blockStart(0, textBlock), delta(0, text("Reading.")), blockStop(0),
            blockStart(1, toolBlock("call_1", "Read")), delta(1, args("")), delta(1, args(#"{"file_"#)),
            delta(1, args(#"path":"/a"}"#)), blockStop(1),
            blockStart(2, toolBlock("call_2", "Grep")), delta(2, args("")), delta(2, args(#"{"pattern":"x"}"#)),
            blockStop(2),
        ] + messageEnd("tool_use", output: 20))
    }

    func testTextThenTwoToolCallsMessage() throws {
        var w = writer(streaming: false)
        let body = textThenTwoTools(&w).last ?? Data()
        XCTAssertEqual(try JSONValue(data: body), message([
            ["type": "text", "text": "Reading."],
            ["type": "tool_use", "id": "call_1", "name": "Read", "input": ["file_path": "/a"]],
            ["type": "tool_use", "id": "call_2", "name": "Grep", "input": ["pattern": "x"]],
        ], stop: "tool_use", output: 20))
    }

    func testToolCallWithoutArgumentsStillDeliversAnObject() throws {
        var s = writer(streaming: true)
        let chunks = [s.toolUseStart(id: "c", name: "Now"), s.toolUseEnd(), s.toolUseEnd(),
                      s.finish(stopReason: .toolUse, usage: .init())]
        assertEvents(events(chunks), [
            messageStart(), blockStart(0, toolBlock("c", "Now")), delta(0, args("")), delta(0, args("{}")),
            blockStop(0),
        ] + messageEnd("tool_use"))

        var m = writer(streaming: false)
        _ = m.toolUseStart(id: "c", name: "Now")
        let body = m.finish(stopReason: .toolUse, usage: .init())
        XCTAssertEqual(try JSONValue(data: body)["content"],
                       [["type": "tool_use", "id": "c", "name": "Now", "input": [:]]])
    }

    func testFinishClosesAnOpenToolCallWithoutArguments() {
        var w = writer(streaming: true)
        let chunks = [w.toolUseStart(id: "c", name: "Now"), w.finish(stopReason: .toolUse, usage: .init())]
        assertEvents(events(chunks), [
            messageStart(), blockStart(0, toolBlock("c", "Now")), delta(0, args("")), delta(0, args("{}")),
            blockStop(0),
        ] + messageEnd("tool_use"))
    }

    func testInvalidToolArgumentsBecomeAnEmptyObjectInTheMessage() throws {
        for bad in [#"{"a":"#, "[1,2]", "\"str\""] {
            var w = writer(streaming: false)
            _ = w.toolUseStart(id: "c", name: "T")
            _ = w.toolUseArguments(bad)
            let body = w.finish(stopReason: .maxTokens, usage: .init())
            XCTAssertEqual(try JSONValue(data: body)["content"]?[0]?["input"], [:], bad)
        }
    }

    func testArgumentsWithoutAnOpenToolCallAreIgnored() {
        var w = writer(streaming: true)
        XCTAssertEqual(w.toolUseArguments("{}"), Data())
        XCTAssertEqual(w.toolUseEnd(), Data())
        let chunks = [w.text("x"), w.toolUseArguments(#"{"a":1}"#), w.toolUseEnd(),
                      w.finish(stopReason: .endTurn, usage: .init())]
        assertEvents(events(chunks), [
            messageStart(), blockStart(0, textBlock), delta(0, text("x")), blockStop(0),
        ] + messageEnd("end_turn"))
    }

    func testEmptyToolIDIsReplacedWithAStableOne() {
        var a = writer(streaming: true)
        var b = writer(streaming: true)
        let first = events([a.toolUseStart(id: "", name: "T")])
        let second = events([b.toolUseStart(id: "", name: "T")])
        let id = first.first { $0.name == "content_block_start" }?.data["content_block"]?["id"]?.asString ?? ""
        XCTAssertTrue(id.hasPrefix("toolu_"))
        XCTAssertEqual(id.count, 30)
        XCTAssertEqual(first, second)
    }

    func testSignatureWithoutThinkingOpensAnEmptyThinkingBlock() {
        var w = writer(streaming: true)
        let chunks = [w.text("Hi"), w.thinkingSignature("s1"), w.thinkingSignature(""), w.thinking("more"),
                      w.finish(stopReason: .endTurn, usage: .init())]
        assertEvents(events(chunks), [
            messageStart(),
            blockStart(0, textBlock), delta(0, text("Hi")), blockStop(0),
            blockStart(1, thinkingBlock), delta(1, signature("s1")), blockStop(1),
            blockStart(2, thinkingBlock), delta(2, thought("more")), blockStop(2),
        ] + messageEnd("end_turn"))
    }

    func testSignatureWithoutThinkingInTheMessage() throws {
        var w = writer(streaming: false)
        _ = w.thinkingSignature("s1")
        _ = w.thinking("later")
        let body = w.finish(stopReason: .endTurn, usage: .init())
        XCTAssertEqual(try JSONValue(data: body)["content"], [
            ["type": "thinking", "thinking": "", "signature": "s1"],
            ["type": "thinking", "thinking": "later", "signature": ""],
        ])
    }

    func testDeltaBeforeStartSendsMessageStartOnceWithZeroUsage() {
        var w = writer(streaming: true)
        let chunks = [w.text("a"), w.start(inputTokens: 99, cacheReadTokens: 9), w.text("b"),
                      w.finish(stopReason: .endTurn, usage: .init(inputTokens: 99))]
        XCTAssertEqual(chunks[1], Data())
        assertEvents(events(chunks), [
            messageStart(), blockStart(0, textBlock), delta(0, text("a")), delta(0, text("b")), blockStop(0),
        ] + messageEnd("end_turn", input: 99))
    }

    func testFinishWithNoContentStillSendsAWholeMessage() throws {
        var s = writer(streaming: true)
        assertEvents(events([s.finish(stopReason: .refusal, usage: .init())]), [messageStart()] + messageEnd("refusal"))
        var m = writer(streaming: false)
        XCTAssertEqual(try JSONValue(data: m.finish(stopReason: .refusal, usage: .init())),
                       message([], stop: "refusal"))
    }

    func testCallsAfterFinishAreIgnored() {
        for streaming in [true, false] {
            var w = writer(streaming: streaming)
            _ = w.text("done")
            XCTAssertFalse(w.finish(stopReason: .endTurn, usage: .init()).isEmpty)
            XCTAssertEqual(w.start(inputTokens: 1), Data())
            XCTAssertEqual(w.text("x"), Data())
            XCTAssertEqual(w.thinking("x"), Data())
            XCTAssertEqual(w.thinkingSignature("x"), Data())
            XCTAssertEqual(w.toolUseStart(id: "a", name: "b"), Data())
            XCTAssertEqual(w.toolUseArguments("{}"), Data())
            XCTAssertEqual(w.toolUseEnd(), Data())
            XCTAssertEqual(w.finish(stopReason: .endTurn, usage: .init()), Data())
            XCTAssertEqual(w.fail(type: "api_error", message: "x"), Data())
            XCTAssertEqual(w.ping(), Data())
        }
    }

    func testFailMidStreamSendsAnErrorEventAndEndsTheWriter() {
        var w = writer(streaming: true)
        let chunks = [w.text("partial"), w.fail(type: "overloaded_error", message: "Upstream is busy"),
                      w.text("ignored"), w.finish(stopReason: .endTurn, usage: .init())]
        assertEvents(events(chunks), [
            messageStart(), blockStart(0, textBlock), delta(0, text("partial")),
            Event(name: "error",
                  data: ["type": "error", "error": ["type": "overloaded_error", "message": "Upstream is busy"]]),
        ])
        XCTAssertTrue(w.hasSentOutput)
    }

    func testFailInMessageModeReturnsTheErrorBody() throws {
        var w = writer(streaming: false)
        _ = w.text("partial")
        XCTAssertFalse(w.hasSentOutput)
        let body = w.fail(type: "rate_limit_error", message: "slow down")
        XCTAssertEqual(try JSONValue(data: body),
                       ["type": "error", "error": ["type": "rate_limit_error", "message": "slow down"]])
        XCTAssertEqual(Writer.httpStatusForFailure(type: "rate_limit_error"), 429)
    }

    func testUnknownErrorTypesBecomeAPIErrorAndLongMessagesAreCut() throws {
        var w = writer(streaming: false)
        let body = w.fail(type: "weird\r\nerror", message: String(repeating: "m", count: 5000))
        let decoded = try JSONValue(data: body)
        XCTAssertEqual(decoded["error"]?["type"], "api_error")
        XCTAssertEqual(decoded["error"]?["message"]?.asString?.count, Writer.maxErrorMessageLength)
    }

    func testHostileTextCannotBreakTheEventFraming() {
        var w = writer(streaming: true)
        let hostile = "line\n\nevent: message_stop\ndata: {}\r\n\r\n\u{0}"
        let chunks = [w.text(hostile), w.toolUseStart(id: "i\nd", name: "n\"ame"),
                      w.finish(stopReason: .endTurn, usage: .init())]
        let got = events(chunks)
        XCTAssertEqual(got.map(\.name), [
            "message_start", "content_block_start", "content_block_delta", "content_block_stop",
            "content_block_start", "content_block_delta", "content_block_delta", "content_block_stop",
            "message_delta", "message_stop",
        ])
        XCTAssertEqual(got[2].data["delta"]?["text"]?.asString, hostile)
        XCTAssertEqual(got[4].data["content_block"]?["id"], "i\nd")
    }

    func testPingIsAStreamOnlyKeepAlive() {
        XCTAssertEqual(events([writer(streaming: true).ping()]), [Event(name: "ping", data: ["type": "ping"])])
        XCTAssertEqual(writer(streaming: false).ping(), Data())
    }

    // MARK: Head and ids

    func testContentTypeAndHeadersFollowTheMode() {
        XCTAssertEqual(writer(streaming: true).contentType, "text/event-stream")
        XCTAssertEqual(writer(streaming: true).responseHeaders["cache-control"], "no-cache")
        XCTAssertEqual(writer(streaming: false).contentType, "application/json")
        XCTAssertEqual(writer(streaming: false).responseHeaders["content-type"], "application/json")
        XCTAssertNil(writer(streaming: false).responseHeaders["cache-control"])
    }

    func testFailureStatusMapping() {
        let expected = ["rate_limit_error": 429, "overloaded_error": 529, "invalid_request_error": 400,
                        "authentication_error": 401, "permission_error": 403, "not_found_error": 404,
                        "api_error": 500, "something_new": 500]
        for (type, status) in expected {
            XCTAssertEqual(Writer.httpStatusForFailure(type: type), status, type)
        }
    }

    func testMessageIDsHaveAnthropicsShapeAndAreStable() {
        let id = Writer.makeMessageID(seed: "seed")
        XCTAssertTrue(id.hasPrefix("msg_"))
        XCTAssertEqual(id.count, 28)
        XCTAssertTrue(id.dropFirst(4).allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) })
        XCTAssertEqual(id, Writer.makeMessageID(seed: "seed"))
        XCTAssertNotEqual(id, Writer.makeMessageID(seed: "seed2"))
        XCTAssertNotEqual(Writer.makeMessageID(), Writer.makeMessageID())
        let uuid = UUID()
        XCTAssertEqual(Writer.makeMessageID(uuid), Writer.makeMessageID(seed: uuid.uuidString))
    }
}

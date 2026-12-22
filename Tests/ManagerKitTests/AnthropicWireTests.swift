import XCTest
@testable import ManagerKit

final class AnthropicWireTests: XCTestCase {
    // MARK: Fixtures

    private let sessionID = "3f1c2a9e-7b6d-4e21-9c0a-55d1e8f0b7aa"

    /// Shaped like a real Claude Code turn: block system prompt with cache markers, a tool round
    /// trip, thinking with a signature, images, a document, a server tool and an unknown block.
    private var claudeCodeBody: String {
        let userID = #"{\"device_id\":\"d1\",\"account_uuid\":\"a1\",\"session_id\":\"\#(sessionID)\"}"#
        return """
        {
          "model": "claude-opus-4-5",
          "max_tokens": 32000,
          "temperature": 1,
          "stream": true,
          "system": [
            {"type": "text", "text": "You are Claude Code.", "cache_control": {"type": "ephemeral"}},
            {"type": "text", "text": "Be brief."}
          ],
          "messages": [
            {"role": "user", "content": "List the files"},
            {"role": "assistant", "content": [
              {"type": "thinking", "thinking": "I should run ls.", "signature": "c2ln"},
              {"type": "text", "text": "Running ls."},
              {"type": "tool_use", "id": "toolu_1", "name": "Bash", "input": {"command": "ls", "timeout": 5000}}
            ]},
            {"role": "user", "content": [
              {"type": "tool_result", "tool_use_id": "toolu_1", "content": "a.txt\\nb.txt"},
              {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": "iVBORw0K"}},
              {"type": "image", "source": {"type": "url", "url": "https://example.com/x.png"}},
              {"type": "document", "source": {"type": "base64", "media_type": "application/pdf", "data": "JVBE"}},
              {"type": "future_block", "payload": [1, 2]},
              {"type": "text", "text": "Now read a.txt", "cache_control": {"type": "ephemeral"}}
            ]},
            {"role": "assistant", "content": [
              {"type": "redacted_thinking", "data": "b3BhcXVl"},
              {"type": "tool_use", "id": "toolu_2", "name": "Read", "input": {"file_path": "/a.txt"}}
            ]},
            {"role": "user", "content": [
              {"type": "tool_result", "tool_use_id": "toolu_2", "is_error": true, "content": [
                {"type": "text", "text": "denied"},
                {"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": "/9j/"}}
              ]}
            ]}
          ],
          "tools": [
            {"name": "Bash", "description": "Run a command",
             "input_schema": {"type": "object", "properties": {"command": {"type": "string"}},
                              "required": ["command"]}},
            {"type": "web_search_20250305", "name": "web_search", "max_uses": 5},
            {"type": "custom", "name": "Glob", "input_schema": {"type": "object"}}
          ],
          "tool_choice": {"type": "auto", "disable_parallel_tool_use": true},
          "thinking": {"type": "adaptive"},
          "output_config": {"effort": "high"},
          "metadata": {"user_id": "\(userID)"},
          "context_management": {"edits": []}
        }
        """
    }

    private func parse(_ body: String) throws -> AnthropicRequest {
        try AnthropicRequest.parse(Data(body.utf8))
    }

    private func minimal(_ extra: String = "", messages: String = #"[{"role":"user","content":"hi"}]"#) -> String {
        #"{"model":"claude-haiku-4-5","messages":\#(messages)\#(extra)}"#
    }

    // MARK: Parsing

    func testParsesARealisticClaudeCodeRequest() throws {
        let r = try parse(claudeCodeBody)
        XCTAssertEqual(r.model, "claude-opus-4-5")
        XCTAssertEqual(r.maxTokens, 32000)
        XCTAssertEqual(r.temperature, 1)
        XCTAssertTrue(r.stream)
        XCTAssertEqual(r.system, [
            .init(text: "You are Claude Code.", cacheControl: ["type": "ephemeral"]),
            .init(text: "Be brief."),
        ])
        XCTAssertEqual(r.systemText, "You are Claude Code.\n\nBe brief.")
        XCTAssertEqual(r.messages.map(\.role), [.user, .assistant, .user, .assistant, .user])
        XCTAssertEqual(r.messages[0].content, [.text("List the files")])
        XCTAssertEqual(r.messages[1].content, [
            .thinking(text: "I should run ls.", signature: "c2ln"),
            .text("Running ls."),
            .toolUse(id: "toolu_1", name: "Bash", input: ["command": "ls", "timeout": 5000]),
        ])
        let third = r.messages[2].content
        XCTAssertEqual(third.count, 6)
        XCTAssertEqual(third[0], .toolResult(toolUseID: "toolu_1", content: [.text("a.txt\nb.txt")], isError: false))
        XCTAssertEqual(third[1], .image(mediaType: "image/png", base64: "iVBORw0K"))
        XCTAssertEqual(third[2], .imageURL("https://example.com/x.png"))
        guard case .document(let doc) = third[3] else { return XCTFail("expected a document") }
        XCTAssertEqual(doc["source"]?["media_type"], "application/pdf")
        XCTAssertEqual(third[4], .other(type: "future_block", raw: ["type": "future_block", "payload": [1, 2]]))
        XCTAssertEqual(third[5], .text("Now read a.txt"))
        XCTAssertEqual(r.messages[3].content[0], .redactedThinking(data: "b3BhcXVl"))
        XCTAssertEqual(r.messages[4].content, [
            .toolResult(toolUseID: "toolu_2",
                        content: [.text("denied"), .image(mediaType: "image/jpeg", base64: "/9j/")], isError: true),
        ])
        XCTAssertEqual(r.tools.map(\.name), ["Bash", "web_search", "Glob"])
        XCTAssertEqual(r.tools.map(\.isServerTool), [false, true, false])
        XCTAssertEqual(r.tools[0].description, "Run a command")
        XCTAssertEqual(r.tools[0].inputSchema["required"], ["command"])
        XCTAssertEqual(r.tools[1].raw["max_uses"], 5)
        XCTAssertEqual(r.tools[1].inputSchema, ["type": "object", "properties": [:]])
        XCTAssertEqual(r.toolChoice, AnthropicRequest.ToolChoice(mode: .auto, disableParallelToolUse: true))
        XCTAssertEqual(r.thinking?.mode, .adaptive)
        XCTAssertEqual(r.thinking?.isOn, true)
        XCTAssertEqual(r.effort, "high")
        XCTAssertEqual(r.sessionID, sessionID)
        XCTAssertEqual(r.raw["context_management"], ["edits": []])
        XCTAssertEqual(r.toolNameByUseID, ["toolu_1": "Bash", "toolu_2": "Read"])
        XCTAssertFalse(r.isSmallModelRequest)
    }

    func testToolSchemaKeepsItsMemberOrder() throws {
        let r = try parse(claudeCodeBody)
        guard case .object(let schema) = r.tools[0].inputSchema else { return XCTFail("schema is not an object") }
        XCTAssertEqual(schema.keys, ["type", "properties", "required"])
        XCTAssertEqual(r.tools[0].inputSchema.serializedString(),
                       #"{"type":"object","properties":{"command":{"type":"string"}},"required":["command"]}"#)
    }

    func testStringSystemAndOptionalFieldsNormalise() throws {
        let r = try parse(minimal(#","system":"Be kind.","stop_sequences":["END"],"top_p":0.9,"top_k":40"#))
        XCTAssertEqual(r.system, [.init(text: "Be kind.")])
        XCTAssertEqual(r.systemText, "Be kind.")
        XCTAssertEqual(r.stopSequences, ["END"])
        XCTAssertEqual(r.topP, 0.9)
        XCTAssertEqual(r.topK, 40)
        XCTAssertFalse(r.stream)
        XCTAssertNil(r.thinking)
        XCTAssertNil(r.toolChoice)
        XCTAssertEqual(r.tools, [])
        XCTAssertTrue(r.isSmallModelRequest)

        let empty = try parse(minimal(#","system":"","tools":null,"metadata":null"#))
        XCTAssertEqual(empty.system, [])
        XCTAssertEqual(empty.systemText, "")
    }

    func testBothThinkingConfigFormsAndUnknownOnesAreKept() throws {
        let enabled = try parse(minimal(#","thinking":{"type":"enabled","budget_tokens":31999}"#)).thinking
        XCTAssertEqual(enabled?.mode, .enabled(budgetTokens: 31999))
        XCTAssertEqual(enabled?.budgetTokens, 31999)
        XCTAssertEqual(enabled?.raw, ["type": "enabled", "budget_tokens": 31999])
        XCTAssertEqual(enabled?.isOn, true)

        let adaptive = try parse(minimal(#","thinking":{"type":"adaptive"}"#)).thinking
        XCTAssertEqual(adaptive?.mode, .adaptive)
        XCTAssertNil(adaptive?.budgetTokens)

        let disabled = try parse(minimal(#","thinking":{"type":"disabled"}"#)).thinking
        XCTAssertEqual(disabled?.isOn, false)

        let future = try parse(minimal(#","thinking":{"type":"interleaved","level":3}"#)).thinking
        XCTAssertEqual(future?.mode, .other("interleaved"))
        XCTAssertEqual(future?.raw["level"], 3)
    }

    func testToolChoiceModes() throws {
        func choice(_ json: String) throws -> AnthropicRequest.ToolChoice? {
            try parse(minimal(#","tool_choice":"# + json)).toolChoice
        }
        XCTAssertEqual(try choice(#"{"type":"any"}"#), AnthropicRequest.ToolChoice(mode: .any))
        XCTAssertEqual(try choice(#"{"type":"none"}"#), AnthropicRequest.ToolChoice(mode: .noTools))
        XCTAssertEqual(try choice(#"{"type":"tool","name":"Read"}"#), AnthropicRequest.ToolChoice(mode: .tool("Read")))
        XCTAssertThrowsError(try choice(#"{"type":"tool"}"#))
        XCTAssertThrowsError(try choice(#"{"type":"sometimes"}"#))
    }

    func testToolUseWithoutInputGetsAnEmptyObject() throws {
        let messages = #"[{"role":"assistant","content":[{"type":"tool_use","id":"t","name":"Now"}]}]"#
        let r = try parse(minimal(messages: messages))
        XCTAssertEqual(r.messages[0].content, [.toolUse(id: "t", name: "Now", input: [:])])
    }

    func testToolResultWithoutContentIsEmpty() throws {
        let messages = #"[{"role":"user","content":[{"type":"tool_result","tool_use_id":"t"}]}]"#
        let r = try parse(minimal(messages: messages))
        XCTAssertEqual(r.messages[0].content, [.toolResult(toolUseID: "t", content: [], isError: false)])
    }

    func testImageWithAnUnknownSourceIsKeptAsOther() throws {
        let messages = #"[{"role":"user","content":[{"type":"image","source":{"type":"file","file_id":"f"}}]}]"#
        guard case .other(let type, let raw) = try parse(minimal(messages: messages)).messages[0].content[0] else {
            return XCTFail("expected .other")
        }
        XCTAssertEqual(type, "image")
        XCTAssertEqual(raw["source"]?["file_id"], "f")
    }

    func testMalformedBodiesAreRejectedWithoutEchoingContent() {
        let secret = "sk-ant-SECRETVALUE"
        let bodies = [
            "",
            "not json \(secret)",
            #"["\#(secret)"]"#,
            #"{"messages":[]}"#,
            #"{"model":5,"messages":[]}"#,
            #"{"model":"","messages":[]}"#,
            #"{"model":"m"}"#,
            #"{"model":"m","messages":"\#(secret)"}"#,
            #"{"model":"m","messages":["\#(secret)"]}"#,
            #"{"model":"m","messages":[{"role":"\#(secret)","content":"x"}]}"#,
            #"{"model":"m","messages":[{"role":"user"}]}"#,
            #"{"model":"m","messages":[{"role":"user","content":5}]}"#,
            #"{"model":"m","messages":[{"role":"user","content":[{"text":"\#(secret)"}]}]}"#,
            #"{"model":"m","messages":[{"role":"user","content":["\#(secret)"]}]}"#,
            #"{"model":"m","messages":[{"role":"user","content":[{"type":"text","text":7}]}]}"#,
            #"{"model":"m","messages":[{"role":"assistant","content":[{"type":"tool_use","name":"x"}]}]}"#,
            #"{"model":"m","messages":[{"role":"user","content":[{"type":"tool_result","tool_use_id":"t","#
                + #""is_error":"\#(secret)"}]}]}"#,
            #"{"model":"m","messages":[{"role":"user","content":[{"type":"image","source":{"type":"base64"}}]}]}"#,
            #"{"model":"m","messages":[],"system":5}"#,
            #"{"model":"m","messages":[],"system":[{"type":"text"}]}"#,
            #"{"model":"m","messages":[],"max_tokens":"\#(secret)"}"#,
            #"{"model":"m","messages":[],"max_tokens":1.5}"#,
            #"{"model":"m","messages":[],"temperature":"hot"}"#,
            #"{"model":"m","messages":[],"stream":"yes"}"#,
            #"{"model":"m","messages":[],"stop_sequences":["a",1]}"#,
            #"{"model":"m","messages":[],"tools":{}}"#,
            #"{"model":"m","messages":[],"tools":[{"description":"\#(secret)"}]}"#,
            #"{"model":"m","messages":[],"tools":[{"name":"x","input_schema":"\#(secret)"}]}"#,
            #"{"model":"m","messages":[],"tool_choice":"auto"}"#,
            #"{"model":"m","messages":[],"thinking":"\#(secret)"}"#,
            #"{"model":"m","messages":[],"thinking":{"type":"enabled","budget_tokens":"\#(secret)"}}"#,
            #"{"model":"m","messages":[],"metadata":"\#(secret)"}"#,
            #"{"model":"m","messages":[],"metadata":{"user_id":5}}"#,
            #"{"model":"m","messages":[],"output_config":"\#(secret)"}"#,
        ]
        for body in bodies {
            XCTAssertThrowsError(try parse(body), body) { error in
                guard case AdapterError.malformedRequest(let reason) = error else {
                    return XCTFail("unexpected error \(error) for \(body)")
                }
                XCTAssertFalse(reason.contains("SECRET"), "reason echoes content: \(reason)")
                XCTAssertLessThan(reason.count, 80)
            }
        }
    }

    func testHostileNestingIsRejectedNotCrashing() {
        let deep = String(repeating: "[", count: 100_000) + String(repeating: "]", count: 100_000)
        let body = #"{"model":"m","messages":[{"role":"user","content":[{"type":"x","p":\#(deep)}]}]}"#
        XCTAssertThrowsError(try parse(body)) { error in
            XCTAssertEqual(error as? AdapterError, .malformedRequest("body is not valid JSON"))
        }
    }

    // MARK: Helpers

    func testConversationKeyFollowsTheSessionIDAndHidesIt() throws {
        let first = try parse(claudeCodeBody)
        var later = first
        later.messages.append(.init(role: .user, content: [.text("more")]))
        XCTAssertEqual(first.conversationKey, later.conversationKey)
        XCTAssertEqual(first.conversationKey.count, 32)
        XCTAssertTrue(first.conversationKey.allSatisfy { "0123456789abcdef".contains($0) })
        XCTAssertFalse(first.conversationKey.contains(sessionID))

        var other = first
        other.metadataUserID = #"{"session_id":"another-session"}"#
        XCTAssertNotEqual(first.conversationKey, other.conversationKey)

        var legacy = first
        legacy.metadataUserID = "user_abc123_account_a1b2_session_\(sessionID)"
        XCTAssertEqual(legacy.sessionID, sessionID)
        XCTAssertEqual(legacy.conversationKey, first.conversationKey)
    }

    func testConversationKeyFallsBackToTheFirstUserMessage() throws {
        var a = try parse(minimal(messages: #"[{"role":"user","content":"Fix the build"}]"#))
        let key = a.conversationKey
        XCTAssertNil(a.sessionID)
        a.messages.append(.init(role: .assistant, content: [.text("Done")]))
        a.messages.append(.init(role: .user, content: [.text("Thanks")]))
        XCTAssertEqual(a.conversationKey, key)

        let b = try parse(minimal(messages: #"[{"role":"user","content":"Fix the tests"}]"#))
        XCTAssertNotEqual(b.conversationKey, key)
    }

    func testHostileSessionIDsAreNotTrusted() throws {
        var r = try parse(minimal(messages: #"[{"role":"user","content":"x"}]"#))
        let fallback = r.conversationKey
        for hostile in [#"{"session_id":"a\nb"}"#, #"{"session_id":""}"#, #"{"session_id":7}"#,
                        "{\"session_id\":\"\(String(repeating: "a", count: 129))\"}",
                        "user_x_session_../../etc", "{not json", "plain"] {
            r.metadataUserID = hostile
            XCTAssertNil(r.sessionID, hostile)
            XCTAssertEqual(r.conversationKey, fallback, hostile)
        }
    }

    func testApproximateInputTokensCountsImagesFlat() throws {
        let words = String(repeating: "a", count: 400)
        let text = AnthropicRequest(model: "m", messages: [.init(role: .user, content: [.text(words)])])
        XCTAssertEqual(text.approximateInputTokens, 100)
        let image = AnthropicRequest(model: "m", messages: [
            .init(role: .user,
                  content: [.image(mediaType: "image/png", base64: String(repeating: "A", count: 4_000_000))]),
        ])
        XCTAssertEqual(image.approximateInputTokens, 1600)
        let parsed = try parse(claudeCodeBody)
        XCTAssertGreaterThan(parsed.approximateInputTokens, 1600 * 3)
    }

    func testJoinedTextSkipsNonTextBlocks() {
        let blocks: [AnthropicRequest.ContentBlock] = [.text("a"), .imageURL("u"), .text("b")]
        XCTAssertEqual(AnthropicRequest.joinedText(blocks), "a\nb")
    }

    func testContentBlocksReencodeToTheWireShape() throws {
        let r = try parse(claudeCodeBody)
        let reparsed = try AnthropicRequest.parse(JSONValue.object([
            "model": "m", "messages": .array(r.messages.map { m in
                ["role": .string(m.role.rawValue), "content": .array(m.content.map(\.json))]
            }),
        ]).serialized())
        XCTAssertEqual(reparsed.messages, r.messages)
    }

    // MARK: JSONValue

    func testIntegersStayExactAndDoublesStayDoubles() throws {
        let v = try JSONValue(parsing:
            #"{"a":9007199254740993,"b":1.0,"c":-0,"d":1e2,"e":9223372036854775808,"f":-12}"#)
        XCTAssertEqual(v["a"], .int(9_007_199_254_740_993))
        XCTAssertEqual(v["b"], .double(1.0))
        XCTAssertEqual(v["c"], .int(0))
        XCTAssertEqual(v["d"], .double(100))
        XCTAssertEqual(v["e"], .double(9_223_372_036_854_775_808))
        XCTAssertEqual(v["f"]?.asInt, -12)
        XCTAssertEqual(v["b"]?.asInt, 1)
        XCTAssertNil(JSONValue.double(1.5).asInt)
        XCTAssertEqual(v.serializedString(),
                       #"{"a":9007199254740993,"b":1.0,"c":0,"d":100.0,"e":9.223372036854776e+18,"f":-12}"#)
        XCTAssertEqual(try JSONValue(data: v.serialized()), v)
    }

    func testObjectsKeepOrderAndCanSerializeSorted() throws {
        let v = try JSONValue(parsing: #"{"z":1,"a":{"y":2,"b":3},"m":[{"q":1,"c":2}]}"#)
        XCTAssertEqual(v.serializedString(), #"{"z":1,"a":{"y":2,"b":3},"m":[{"q":1,"c":2}]}"#)
        XCTAssertEqual(v.serializedString(sortedKeys: true), #"{"a":{"b":3,"y":2},"m":[{"c":2,"q":1}],"z":1}"#)
        XCTAssertEqual(try JSONValue(parsing: #"{"a":1,"z":2}"#), try JSONValue(parsing: #"{"z":2,"a":1}"#))
    }

    func testDuplicateKeysKeepFirstPositionAndLastValue() throws {
        let v = try JSONValue(parsing: #"{"a":1,"b":2,"a":3}"#)
        XCTAssertEqual(v.serializedString(), #"{"a":3,"b":2}"#)
    }

    func testObjectMutationAddsAndRemovesMembers() {
        var o: JSONObject = ["a": 1, "b": 2]
        o["c"] = 3
        o["a"] = nil
        o["b"] = "two"
        XCTAssertEqual(o.keys, ["b", "c"])
        XCTAssertEqual(o.map(\.key), ["b", "c"])
        XCTAssertEqual(JSONValue.object(o).serializedString(), #"{"b":"two","c":3}"#)
    }

    func testStringsRoundTripEscapesAndUnicode() throws {
        let original = "quote \" backslash \\ slash / nl \n tab \t nul \u{0} bell \u{7} é 😀 \u{2028}"
        let v = JSONValue.string(original)
        let wire = v.serializedString()
        XCTAssertFalse(wire.contains("\n"))
        XCTAssertTrue(wire.contains(#"\u0000"#))
        XCTAssertEqual(try JSONValue(parsing: wire), v)
        XCTAssertEqual(try JSONValue(parsing: #""\ud83d\ude00 \u00e9 \/""#), "😀 é /")
        XCTAssertEqual(try JSONValue(parsing: #""\ud83d x""#), "\u{FFFD} x")
        XCTAssertEqual(try JSONValue(data: Data([0x22, 0xFF, 0x22])), "\u{FFFD}")
    }

    func testParserRejectsInvalidDocuments() {
        let invalid = ["", " ", "{", "[1,]", "{\"a\":1,}", "01", "1.", "-", ".5", "+1", "1e", "1e999", "NaN",
                       "tru", "nul", "\"abc", "\"a\nb\"", "\"\\x\"", "\"\\u12\"", "{\"a\" 1}", "{a:1}", "[1 2]",
                       "1 2", "{}x", "'a'"]
        for text in invalid {
            XCTAssertThrowsError(try JSONValue(parsing: text), text)
        }
    }

    func testNestingLimit() throws {
        let levels = JSONValue.maxDepth + 1
        let ok = String(repeating: "[", count: levels) + String(repeating: "]", count: levels)
        XCTAssertNoThrow(try JSONValue(parsing: ok))
        let tooDeep = "[" + ok + "]"
        XCTAssertThrowsError(try JSONValue(parsing: tooDeep)) { error in
            XCTAssertEqual((error as? JSONValue.ParseError)?.reason, "nesting too deep")
        }
    }

    func testAccessorsReturnNilForTheWrongShape() {
        let v: JSONValue = ["s": "x", "n": 2, "d": 2.5, "b": true, "a": [1, nil], "o": ["k": "v"]]
        XCTAssertEqual(v["s"]?.asString, "x")
        XCTAssertNil(v["s"]?.asInt)
        XCTAssertEqual(v["n"]?.asDouble, 2)
        XCTAssertEqual(v["d"]?.asDouble, 2.5)
        XCTAssertEqual(v["b"]?.asBool, true)
        XCTAssertNil(v["n"]?.asBool)
        XCTAssertEqual(v["a"]?[0], 1)
        XCTAssertEqual(v["a"]?[1]?.isNull, true)
        XCTAssertNil(v["a"]?[2])
        XCTAssertNil(v["a"]?[-1])
        XCTAssertEqual(v["o"]?.asObject?["k"], "v")
        XCTAssertNil(v["missing"])
        XCTAssertNil(v["s"]?["k"])
        XCTAssertNil(v[0])
    }

    func testCodableRoundTrip() throws {
        let v: JSONValue = ["i": 3, "d": 0.5, "s": "x", "b": false, "n": nil, "a": [1, "two"], "o": ["k": [:]]]
        let data = try JSONEncoder().encode(v)
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: data), v)
        XCTAssertEqual(try JSONValue(data: data), v)
    }
}

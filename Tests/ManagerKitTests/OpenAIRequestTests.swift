import XCTest
@testable import ManagerKit

final class OpenAIRequestTests: XCTestCase {
    private let reasoningID = "rs_0cc0ab424562d6d2016b2b039d973487d1a6e23db61f916c78"
    private let encrypted = "gAAAAABrKwOeYiI1j88OJdMweeM_DEgrjCuQg-iTN8tyr06O9qq75_orw6e6Otan"

    // MARK: Helpers

    private func request(_ json: String, file: StaticString = #filePath, line: UInt = #line) -> AnthropicRequest {
        do {
            return try AnthropicRequest.parse(Data(json.utf8))
        } catch {
            XCTFail("fixture does not parse: \(error)", file: file, line: line)
            return AnthropicRequest(model: "x")
        }
    }

    private func body(_ json: String, backend: OpenAIBackend = .chatGPT) -> JSONValue {
        let r = request(json)
        return OpenAIRequest.body(for: r, model: "gpt-5.6-luna", backend: backend, names: OpenAIToolNames(request: r))
    }

    private func input(_ messages: String, backend: OpenAIBackend = .chatGPT) -> [JSONValue] {
        body(#"{"model":"claude-opus-4-5","max_tokens":100,"messages":"# + messages + "}", backend: backend)["input"]?
            .asArray ?? []
    }

    private func userText(_ s: String) -> JSONValue {
        ["type": "message", "role": "user", "content": [["type": "input_text", "text": .string(s)]]]
    }

    private func signature(_ backend: OpenAIBackend = .chatGPT) -> String {
        OpenAIReasoningSignature.encode(.init(id: reasoningID, encryptedContent: encrypted), backend: backend)!
    }

    // MARK: Top level

    func testTopLevelFieldsFollowTheObservedClassicShape() {
        let b = body("""
        {"model":"claude-opus-4-5","max_tokens":32000,"temperature":0.7,"top_p":0.9,"top_k":5,"stream":true,
         "system":[{"type":"text","text":"You are Claude Code."},{"type":"text","text":"Be brief.",
         "cache_control":{"type":"ephemeral"}}],
         "messages":[{"role":"user","content":"hi"}]}
        """)
        XCTAssertEqual(b["model"], "gpt-5.6-luna")
        XCTAssertEqual(b["stream"], true)
        XCTAssertEqual(b["store"], false)
        XCTAssertEqual(b["instructions"], "You are Claude Code.\n\nBe brief.")
        XCTAssertEqual(b["input"], [userText("hi")])
        XCTAssertEqual(b["include"], ["reasoning.encrypted_content"])
        XCTAssertEqual(b["max_output_tokens"], 32000)
        XCTAssertEqual(b["reasoning"]?["summary"], "auto")
        XCTAssertNil(b["temperature"])
        XCTAssertNil(b["top_p"])
        XCTAssertNil(b["top_k"])
        XCTAssertNil(b["tools"])
        XCTAssertNil(b["tool_choice"])
        XCTAssertEqual(b["prompt_cache_key"]?.asString?.count, 32)
    }

    func testEmptySystemSendsNoInstructions() {
        XCTAssertNil(body(#"{"model":"m","messages":[{"role":"user","content":"hi"}]}"#)["instructions"])
    }

    func testMaxOutputTokensHasAFloorAndIsOmittedWhenAbsent() {
        XCTAssertEqual(body(#"{"model":"m","max_tokens":1024,"messages":[]}"#)["max_output_tokens"], 16384)
        XCTAssertEqual(body(#"{"model":"m","max_tokens":64000,"messages":[]}"#)["max_output_tokens"], 64000)
        XCTAssertNil(body(#"{"model":"m","messages":[]}"#)["max_output_tokens"])
    }

    func testEffortMappingTable() {
        let cases: [(String, String)] = [
            ("", "low"),
            (#","thinking":{"type":"disabled"}"#, "low"),
            (#","thinking":{"type":"enabled","budget_tokens":1024}"#, "low"),
            (#","thinking":{"type":"enabled","budget_tokens":3999}"#, "low"),
            (#","thinking":{"type":"enabled","budget_tokens":4000}"#, "medium"),
            (#","thinking":{"type":"enabled","budget_tokens":15999}"#, "medium"),
            (#","thinking":{"type":"enabled","budget_tokens":16000}"#, "high"),
            (#","thinking":{"type":"enabled","budget_tokens":31999}"#, "high"),
            (#","thinking":{"type":"adaptive"}"#, "medium"),
            (#","thinking":{"type":"adaptive"},"output_config":{"effort":"high"}"#, "high"),
            (#","thinking":{"type":"disabled"},"output_config":{"effort":"low"}"#, "low"),
            (#","output_config":{"effort":"medium"}"#, "medium"),
            (#","output_config":{"effort":"xhigh"}"#, "xhigh"),
            (#","output_config":{"effort":"max"}"#, "xhigh"),
            (#","thinking":{"type":"adaptive"},"output_config":{"effort":"bogus"}"#, "medium"),
        ]
        for (extra, expected) in cases {
            let b = body(#"{"model":"claude-opus-4-5","messages":[]"# + extra + "}")
            XCTAssertEqual(b["reasoning"]?["effort"]?.asString, expected, extra)
        }
    }

    func testSmallModelRequestsAlwaysUseLowEffort() {
        let b = body(#"{"model":"claude-haiku-4-5","messages":[],"thinking":{"type":"enabled","budget_tokens":30000},"#
                     + #""output_config":{"effort":"max"}}"#)
        XCTAssertEqual(b["reasoning"]?["effort"], "low")
    }

    // MARK: Content

    func testUserTextAndImagesBecomeInputParts() {
        let items = input("""
        [{"role":"user","content":[{"type":"text","text":"look"},
          {"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBORw0KGgo="}},
          {"type":"image","source":{"type":"url","url":"https://example.com/a.jpg"}},
          {"type":"image","source":{"type":"base64","media_type":"text/html;x","data":"PGh0bWw+"}},
          {"type":"image","source":{"type":"url","url":"file:///etc/passwd"}}]}]
        """)
        XCTAssertEqual(items, [["type": "message", "role": "user", "content": [
            ["type": "input_text", "text": "look"],
            ["type": "input_image", "image_url": "data:image/png;base64,iVBORw0KGgo="],
            ["type": "input_image", "image_url": "https://example.com/a.jpg"],
            ["type": "input_text", "text": .string(OpenAIRequest.imagePlaceholder)],
            ["type": "input_text", "text": .string(OpenAIRequest.imagePlaceholder)],
        ]]])
    }

    func testDocumentsBecomePlaceholdersUnlessTheyArePlainText() {
        let items = input("""
        [{"role":"user","content":[
          {"type":"document","source":{"type":"base64","media_type":"application/pdf","data":"JVBERi0="}},
          {"type":"document","source":{"type":"text","media_type":"text/plain","data":"notes"}}]}]
        """)
        XCTAssertEqual(items, [["type": "message", "role": "user", "content": [
            ["type": "input_text", "text": .string(OpenAIRequest.documentPlaceholder)],
            ["type": "input_text", "text": "notes"],
        ]]])
    }

    func testAssistantTextAndToolUseBecomeMessageAndFunctionCall() {
        let items = input("""
        [{"role":"user","content":"time?"},
         {"role":"assistant","content":[{"type":"text","text":"Checking."},
           {"type":"tool_use","id":"toolu_1","name":"get_time","input":{"tz":"UTC","n":[1,2]}}]},
         {"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"12:34 UTC"}]}]
        """)
        XCTAssertEqual(items, [
            userText("time?"),
            ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Checking."]]],
            ["type": "function_call", "call_id": "toolu_1", "name": "get_time", "arguments": #"{"tz":"UTC","n":[1,2]}"#],
            ["type": "function_call_output", "call_id": "toolu_1", "output": "12:34 UTC"],
        ])
        XCTAssertNil(items[2]["id"], "replayed calls carry no fc_ id")
    }

    func testToolResultsAreSplitOutBeforeTheUserTextInOrder() {
        let items = input("""
        [{"role":"assistant","content":[{"type":"tool_use","id":"a","name":"t","input":{}},
                                        {"type":"tool_use","id":"b","name":"t","input":{}}]},
         {"role":"user","content":[{"type":"text","text":"before"},
           {"type":"tool_result","tool_use_id":"a","content":[{"type":"text","text":"A1"},{"type":"text","text":"A2"}]},
           {"type":"text","text":"between"},
           {"type":"tool_result","tool_use_id":"b","content":"boom","is_error":true}]}]
        """)
        XCTAssertEqual(Array(items.dropFirst(2)), [
            ["type": "function_call_output", "call_id": "a", "output": "A1\nA2"],
            ["type": "function_call_output", "call_id": "b", "output": "[tool error] boom"],
            ["type": "message", "role": "user", "content": [["type": "input_text", "text": "before"],
                                                            ["type": "input_text", "text": "between"]]],
        ])
    }

    func testToolResultWithImageBecomesAPartList() {
        let items = input("""
        [{"role":"assistant","content":[{"type":"tool_use","id":"a","name":"shot","input":{}}]},
         {"role":"user","content":[{"type":"tool_result","tool_use_id":"a","is_error":true,"content":[
           {"type":"text","text":"screen"},
           {"type":"image","source":{"type":"base64","media_type":"image/jpeg","data":"/9j/"}}]}]}]
        """)
        XCTAssertEqual(items[1], ["type": "function_call_output", "call_id": "a", "output": [
            ["type": "input_text", "text": "[tool error]"],
            ["type": "input_text", "text": "screen"],
            ["type": "input_image", "image_url": "data:image/jpeg;base64,/9j/"],
        ]])
    }

    func testOrphanCallsGetASynthesisedOutput() {
        let items = input("""
        [{"role":"assistant","content":[{"type":"tool_use","id":"a","name":"t","input":{}},
                                        {"type":"tool_use","id":"b","name":"t","input":{}}]},
         {"role":"user","content":[{"type":"tool_result","tool_use_id":"b","content":"B"},{"type":"text","text":"go"}]},
         {"role":"assistant","content":[{"type":"tool_use","id":"c","name":"t","input":{}}]}]
        """)
        let outputs = items.filter { $0["type"] == "function_call_output" }
        XCTAssertEqual(outputs, [
            ["type": "function_call_output", "call_id": "b", "output": "B"],
            ["type": "function_call_output", "call_id": "a", "output": "[no result]"],
            ["type": "function_call_output", "call_id": "c", "output": "[no result]"],
        ])
        XCTAssertEqual(items.last?["call_id"], "c", "a trailing call is answered at the end")
        XCTAssertEqual(items[4], userText("go"), "synthesised outputs precede the user's text")
    }

    func testResultWithoutAMatchingCallIsKeptAsText() {
        let items = input(#"[{"role":"user","content":[{"type":"tool_result","tool_use_id":"ghost","content":"x"}]}]"#)
        XCTAssertEqual(items, [userText("[tool result] x")])
    }

    func testServerToolsAndUnknownBlocksAreSkipped() {
        let b = body("""
        {"model":"m","messages":[
          {"role":"assistant","content":[{"type":"server_tool_use","id":"srvtoolu_1","name":"web_search","input":{}},
            {"type":"web_search_tool_result","tool_use_id":"srvtoolu_1","content":[]},
            {"type":"redacted_thinking","data":"abc"},{"type":"text","text":"done"}]},
          {"role":"user","content":[{"type":"mystery","x":1},{"type":"text","text":"ok"}]}],
         "tools":[{"type":"web_search_20250305","name":"web_search","max_uses":5},
                  {"name":"Read","description":"Reads","input_schema":{"type":"object","properties":{"p":{"type":"string"}}}}]}
        """)
        XCTAssertEqual(b["input"], [
            ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "done"]]],
            userText("ok"),
        ])
        XCTAssertEqual(b["tools"], [["type": "function", "name": "Read", "description": "Reads", "strict": false,
                                     "parameters": ["type": "object", "properties": ["p": ["type": "string"]]]]])
    }

    // MARK: Reasoning

    func testOwnThinkingBlockReplaysAsAReasoningItemInPlace() {
        let items = input("""
        [{"role":"user","content":"q"},
         {"role":"assistant","content":[{"type":"thinking","thinking":"Plan it","signature":"\(signature())"},
           {"type":"text","text":"paris"},
           {"type":"tool_use","id":"a","name":"t","input":{}}]},
         {"role":"user","content":[{"type":"tool_result","tool_use_id":"a","content":"r"}]}]
        """)
        XCTAssertEqual(items[1], ["type": "reasoning", "id": .string(reasoningID),
                                  "summary": [["type": "summary_text", "text": "Plan it"]],
                                  "encrypted_content": .string(encrypted)])
        XCTAssertEqual(items[2]["role"], "assistant")
        XCTAssertEqual(items[3]["type"], "function_call")
    }

    func testEmptyThinkingTextReplaysWithAnEmptySummary() {
        let items = input("""
        [{"role":"assistant","content":[{"type":"thinking","thinking":"","signature":"\(signature())"}]}]
        """)
        XCTAssertEqual(items, [["type": "reasoning", "id": .string(reasoningID), "summary": [],
                                "encrypted_content": .string(encrypted)]])
    }

    func testForeignAndCrossBackendThinkingIsDropped() {
        let gemini = "mgr1.gemini." + OpenAIReasoningSignature.base64URL(Data(#"{"x":1}"#.utf8))
        let forged = OpenAIReasoningSignature.prefix + OpenAIReasoningSignature.base64URL(
            Data(#"{"b":"chatgpt","id":"rs_1\n","ec":"abc"}"#.utf8))
        for sig in ["EqQBCkgIARABGAIiQL2…realClaudeSignature", gemini, signature(.apiKey), forged,
                    OpenAIReasoningSignature.prefix + "%%%", ""] {
            let items = input("""
            [{"role":"assistant","content":[{"type":"thinking","thinking":"secret plan","signature":"\(sig)"},
              {"type":"text","text":"a"}]}]
            """)
            XCTAssertEqual(items, [["type": "message", "role": "assistant",
                                    "content": [["type": "output_text", "text": "a"]]]], sig)
        }
        let unsigned = input(#"[{"role":"assistant","content":[{"type":"thinking","thinking":"t"}]}]"#)
        XCTAssertEqual(unsigned, [])
    }

    func testSignatureRoundTripsAndRejectsHostileContent() {
        let item = OpenAIReasoningSignature.Item(id: reasoningID, encryptedContent: encrypted)
        let sig = OpenAIReasoningSignature.encode(item, backend: .apiKey)!
        XCTAssertTrue(sig.hasPrefix("mgr1.openai."))
        XCTAssertFalse(sig.contains("+") || sig.contains("/") || sig.contains("="))
        XCTAssertEqual(OpenAIReasoningSignature.decode(sig, backend: .apiKey), item)
        XCTAssertNil(OpenAIReasoningSignature.encode(.init(id: "rs 1", encryptedContent: "x"), backend: .apiKey))
        XCTAssertNil(OpenAIReasoningSignature.encode(.init(id: "rs_1", encryptedContent: ""), backend: .apiKey))
        XCTAssertNil(OpenAIReasoningSignature.encode(.init(id: "rs_1", encryptedContent: "a\"b"), backend: .apiKey))
    }

    // MARK: Tools

    func testToolNamesAreMappedDeterministicallyAndRoundTrip() {
        let long = "mcp__" + String(repeating: "server", count: 12) + "__tool"
        let dotted = "mcp__my.server__do-thing"
        let fine = "mcp__github__create_issue"
        let names = OpenAIToolNames(names: [long, dotted, fine])
        for name in [long, dotted] {
            let v = names.vendor(name)
            XCTAssertTrue(OpenAIToolNames.isAcceptable(v), v)
            XCTAssertNotEqual(v, name)
            XCTAssertEqual(names.claude(v), name)
            XCTAssertEqual(OpenAIToolNames(names: [name]).vendor(name), v, "deterministic")
        }
        XCTAssertEqual(names.vendor(fine), fine)
        XCTAssertEqual(names.claude("unknown_tool"), "unknown_tool")
        XCTAssertNotEqual(OpenAIToolNames.vendorName(for: "a.b"), OpenAIToolNames.vendorName(for: "a:b"),
                          "names that sanitise alike still differ by hash")
        XCTAssertTrue(OpenAIToolNames.isAcceptable(OpenAIToolNames.vendorName(for: "…")))
    }

    func testMappedNamesAreUsedInDefinitionsCallsAndChoice() {
        let long = "mcp__" + String(repeating: "x", count: 70)
        let b = body("""
        {"model":"m","messages":[{"role":"assistant","content":[{"type":"tool_use","id":"a","name":"\(long)","input":{}}]}],
         "tools":[{"name":"\(long)","input_schema":{"type":"object"}}],
         "tool_choice":{"type":"tool","name":"\(long)"}}
        """)
        let mapped = OpenAIToolNames.vendorName(for: long)
        XCTAssertEqual(b["tools"]?[0]?["name"]?.asString, mapped)
        XCTAssertEqual(b["input"]?[0]?["name"]?.asString, mapped)
        XCTAssertEqual(b["tool_choice"], ["type": "function", "name": .string(mapped)])
    }

    func testToolChoiceModesAndParallelCalls() {
        let tools = #""tools":[{"name":"t","input_schema":{"type":"object"}}]"#
        let cases: [(String, JSONValue, Bool)] = [
            ("", "auto", true),
            (#","tool_choice":{"type":"auto"}"#, "auto", true),
            (#","tool_choice":{"type":"any"}"#, "required", true),
            (#","tool_choice":{"type":"none"}"#, "none", true),
            (#","tool_choice":{"type":"tool","name":"t"}"#, ["type": "function", "name": "t"], true),
            (#","tool_choice":{"type":"tool","name":"gone"}"#, "auto", true),
            (#","tool_choice":{"type":"auto","disable_parallel_tool_use":true}"#, "auto", false),
        ]
        for (extra, choice, parallel) in cases {
            let b = body(#"{"model":"m","messages":[],"# + tools + extra + "}")
            XCTAssertEqual(b["tool_choice"], choice, extra)
            XCTAssertEqual(b["parallel_tool_calls"], .bool(parallel), extra)
        }
    }

    // MARK: Session id

    func testSessionIDIsADeterministicUUIDOfTheConversationKey() {
        let a = OpenAIRequest.sessionID(conversationKey: "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(a, OpenAIRequest.sessionID(conversationKey: "0123456789abcdef0123456789abcdef"))
        XCTAssertNotEqual(a, OpenAIRequest.sessionID(conversationKey: "fedcba9876543210fedcba9876543210"))
        let s = a.uuidString
        XCTAssertEqual(Array(s)[14], "5", "version nibble")
        XCTAssertTrue("89AB".contains(Array(s)[19]), "variant nibble")
    }
}

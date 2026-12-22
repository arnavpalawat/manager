import XCTest
@testable import ManagerKit

final class GeminiRequestTests: XCTestCase {
    private let sentinel = JSONValue.string(GeminiThoughtSignature.skipValidator)

    // MARK: Helpers

    private func parse(_ json: JSONValue, file: StaticString = #filePath, line: UInt = #line) -> AnthropicRequest {
        do {
            return try AnthropicRequest.parse(json.serialized())
        } catch {
            XCTFail("request did not parse: \(error)", file: file, line: line)
            return AnthropicRequest(model: "x")
        }
    }

    private func request(messages: [JSONValue], extra: JSONObject = [:]) -> AnthropicRequest {
        var o: JSONObject = ["model": "claude-sonnet-4-5", "max_tokens": 1024, "messages": .array(messages)]
        for (key, value) in extra { o[key] = value }
        return parse(.object(o))
    }

    private func body(_ request: AnthropicRequest, model: String = "gemini-2.5-pro", backend: GeminiBackend = .apiKey,
                      sanitize: Bool = false, known: [String: String] = [:]) -> JSONValue {
        .object(GeminiRequest.body(request, model: model, backend: backend, names: GeminiToolNames(request: request),
                                   sanitizeSchemas: sanitize, knownSignature: { known[$0] }))
    }

    private func user(_ content: JSONValue) -> JSONValue { ["role": "user", "content": content] }
    private func assistant(_ content: JSONValue) -> JSONValue { ["role": "assistant", "content": content] }

    private func toolUse(_ id: String, _ name: String, _ input: JSONValue = [:]) -> JSONValue {
        ["type": "tool_use", "id": .string(id), "name": .string(name), "input": input]
    }

    private func toolResult(_ id: String, _ text: String, isError: Bool = false) -> JSONValue {
        var o: JSONObject = ["type": "tool_result", "tool_use_id": .string(id), "content": .string(text)]
        if isError { o["is_error"] = true }
        return .object(o)
    }

    private func call(_ id: String, _ name: String, _ args: JSONValue = [:], signature: JSONValue? = nil) -> JSONValue {
        var o: JSONObject = ["functionCall": ["name": .string(name), "args": args, "id": .string(id)]]
        if let signature { o["thoughtSignature"] = signature }
        return .object(o)
    }

    private func response(_ id: String, _ name: String, _ response: JSONValue) -> JSONValue {
        ["functionResponse": ["name": .string(name), "response": response, "id": .string(id)]]
    }

    // MARK: System and text

    func testSystemStringBecomesOneInstructionPart() {
        let r = request(messages: [user("hi")], extra: ["system": "Be terse."])
        XCTAssertEqual(body(r)["systemInstruction"], ["parts": [["text": "Be terse."]]])
        XCTAssertEqual(body(r)["contents"], [["role": "user", "parts": [["text": "hi"]]]])
    }

    func testSystemBlocksBecomeOnePartEachAndEmptyOnesAreSkipped() {
        let system: JSONValue = [["type": "text", "text": "A", "cache_control": ["type": "ephemeral"]],
                                 ["type": "text", "text": ""], ["type": "text", "text": "B"]]
        let r = request(messages: [user("hi")], extra: ["system": system])
        XCTAssertEqual(body(r)["systemInstruction"], ["parts": [["text": "A"], ["text": "B"]]])
    }

    func testNoSystemPromptOmitsSystemInstruction() {
        XCTAssertNil(body(request(messages: [user("hi")]))["systemInstruction"])
    }

    func testConsecutiveSameRoleMessagesAreMergedAndRolesRenamed() {
        let r = request(messages: [user("one"), user([["type": "text", "text": "two"]]), assistant("three"),
                                   assistant([["type": "text", "text": ""], ["type": "text", "text": "four"]]),
                                   user("five")])
        XCTAssertEqual(body(r)["contents"], [
            ["role": "user", "parts": [["text": "one"], ["text": "two"]]],
            ["role": "model", "parts": [["text": "three"], ["text": "four"]]],
            ["role": "user", "parts": [["text": "five"]]],
        ])
    }

    func testHistoryThatStartsWithTheModelGetsALeadingUserTurn() {
        let r = request(messages: [assistant("I was saying"), user("go on")])
        let contents = body(r)["contents"]?.asArray ?? []
        XCTAssertEqual(contents.first?["role"], "user")
        XCTAssertEqual(contents.count, 3)
    }

    func testTurnsLeftEmptyAfterDroppingBlocksDisappear() {
        let r = request(messages: [user("a"), assistant([["type": "redacted_thinking", "data": "xyz"]]), user("b")])
        XCTAssertEqual(body(r)["contents"], [["role": "user", "parts": [["text": "a"], ["text": "b"]]]])
    }

    // MARK: Media

    func testBase64ImageBecomesInlineData() {
        let image: JSONValue = ["type": "image",
                                "source": ["type": "base64", "media_type": "image/png", "data": "iVBOR"]]
        let r = request(messages: [user([image, ["type": "text", "text": "what is this"]])])
        XCTAssertEqual(body(r)["contents"]?[0]?["parts"], [
            ["inlineData": ["mimeType": "image/png", "data": "iVBOR"]], ["text": "what is this"],
        ])
    }

    func testUnsupportedImagesBecomeShortNotes() {
        let gif: JSONValue = ["type": "image", "source": ["type": "base64", "media_type": "image/gif", "data": "R0lG"]]
        let url: JSONValue = ["type": "image", "source": ["type": "url", "url": "https://example.com/a.png"]]
        let parts = body(request(messages: [user([gif, url])]))["contents"]?[0]?["parts"]?.asArray ?? []
        XCTAssertEqual(parts.count, 2)
        XCTAssertTrue(parts.allSatisfy { $0["text"]?.asString?.hasPrefix("[An image") == true })
        XCTAssertFalse(parts.contains { $0["inlineData"] != nil })
    }

    func testPdfBecomesInlineDataTextDocumentBecomesTextOthersBecomeNotes() {
        let pdf: JSONValue = ["type": "document",
                              "source": ["type": "base64", "media_type": "application/pdf", "data": "JVBER"]]
        let text: JSONValue = ["type": "document", "title": "notes",
                               "source": ["type": "text", "media_type": "text/plain", "data": "hello"]]
        let url: JSONValue = ["type": "document", "source": ["type": "url", "url": "https://example.com/a.pdf"]]
        let parts = body(request(messages: [user([pdf, text, url])]))["contents"]?[0]?["parts"]?.asArray ?? []
        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual(parts[0], ["inlineData": ["mimeType": "application/pdf", "data": "JVBER"]])
        XCTAssertEqual(parts[1], ["text": "[Document: notes]\nhello"])
        XCTAssertEqual(parts[2]["text"]?.asString?.hasPrefix("[A document was omitted"), true)
    }

    func testUnknownBlocksAndServerToolBlocksAreSkipped() {
        let r = request(messages: [
            user("search"),
            assistant([["type": "server_tool_use", "id": "srvtoolu_1", "name": "web_search", "input": [:]],
                       ["type": "web_search_tool_result", "tool_use_id": "srvtoolu_1", "content": []],
                       ["type": "text", "text": "found"]]),
            user("thanks"),
        ])
        XCTAssertEqual(body(r)["contents"]?[1], ["role": "model", "parts": [["text": "found"]]])
    }

    // MARK: Tools in history

    func testToolUseAndResultBecomeCallAndResponseWithTheNameLookedUp() {
        let r = request(messages: [
            user("list files"),
            assistant([["type": "text", "text": "Listing."], toolUse("toolu_1", "Bash", ["command": "ls"])]),
            user([toolResult("toolu_1", "a.txt")]),
        ])
        XCTAssertEqual(body(r)["contents"], [
            ["role": "user", "parts": [["text": "list files"]]],
            ["role": "model", "parts": [["text": "Listing."],
                                        call("toolu_1", "Bash", ["command": "ls"], signature: sentinel)]],
            ["role": "user", "parts": [response("toolu_1", "Bash", ["output": "a.txt"])]],
        ])
    }

    func testErrorResultUsesTheErrorKeyAndKeepsImagesAsFollowingParts() {
        let jpeg: JSONValue = ["type": "image",
                               "source": ["type": "base64", "media_type": "image/jpeg", "data": "/9j"]]
        let content: JSONValue = [["type": "text", "text": "line 1"], ["type": "text", "text": "line 2"], jpeg]
        let r = request(messages: [
            user("go"), assistant([toolUse("toolu_1", "Read")]),
            user([["type": "tool_result", "tool_use_id": "toolu_1", "content": content, "is_error": true],
                  ["type": "text", "text": "and?"]]),
        ])
        XCTAssertEqual(body(r)["contents"]?[2]?["parts"], [
            response("toolu_1", "Read", ["error": "line 1\nline 2"]),
            ["inlineData": ["mimeType": "image/jpeg", "data": "/9j"]],
            ["text": "and?"],
        ])
    }

    func testCallWithoutAResultGetsASynthesisedResponse() {
        let r = request(messages: [
            user("go"),
            assistant([toolUse("toolu_1", "Bash"), toolUse("toolu_2", "Read")]),
            user([toolResult("toolu_2", "ok"), ["type": "text", "text": "I interrupted the first"]]),
        ])
        XCTAssertEqual(body(r)["contents"]?[2]?["parts"], [
            response("toolu_1", "Bash", GeminiRequest.missingResult),
            response("toolu_2", "Read", ["output": "ok"]),
            ["text": "I interrupted the first"],
        ])
    }

    func testHistoryEndingInCallsGetsAResponseTurn() {
        let r = request(messages: [user("go"), assistant([toolUse("toolu_1", "Bash")])])
        let contents = body(r)["contents"]?.asArray ?? []
        XCTAssertEqual(contents.count, 3)
        XCTAssertEqual(contents[2],
                       ["role": "user", "parts": [response("toolu_1", "Bash", GeminiRequest.missingResult)]])
    }

    func testParallelResponsesFollowCallOrderAndComeBeforeText() {
        let r = request(messages: [
            user("go"),
            assistant([toolUse("toolu_a", "Glob"), toolUse("toolu_b", "Grep"), toolUse("toolu_c", "Read")]),
            user([["type": "text", "text": "note"], toolResult("toolu_c", "C"), toolResult("toolu_a", "A"),
                  toolResult("toolu_b", "B")]),
        ])
        let contents = body(r)["contents"]?.asArray ?? []
        XCTAssertEqual(contents[1]["parts"], [call("toolu_a", "Glob", signature: sentinel), call("toolu_b", "Grep"),
                                              call("toolu_c", "Read")])
        XCTAssertEqual(contents[2]["parts"], [response("toolu_a", "Glob", ["output": "A"]),
                                              response("toolu_b", "Grep", ["output": "B"]),
                                              response("toolu_c", "Read", ["output": "C"]), ["text": "note"]])
    }

    func testResultWithoutAMatchingCallBecomesText() {
        let r = request(messages: [user([toolResult("toolu_gone", "stale output")]), assistant("ok"), user("next")])
        let parts = body(r)["contents"]?[0]?["parts"]?.asArray ?? []
        XCTAssertEqual(parts, [["text": "[Result of an earlier tool call]\nstale output"]])
    }

    func testResultAnsweringACallFromAnOlderTurnBecomesText() {
        let r = request(messages: [
            user("go"), assistant([toolUse("toolu_1", "Bash")]), user([toolResult("toolu_1", "done")]),
            assistant("summary"), user([toolResult("toolu_1", "again", isError: true)]),
        ])
        let contents = body(r)["contents"]?.asArray ?? []
        XCTAssertEqual(contents.last, ["role": "user", "parts": [["text": "[Error from an earlier tool call]\nagain"]]])
    }

    func testNonObjectToolInputIsWrapped() {
        let r = request(messages: [user("go"), assistant([toolUse("toolu_1", "Echo", "plain")]),
                                   user([toolResult("toolu_1", "x")])])
        XCTAssertEqual(body(r)["contents"]?[1]?["parts"]?[0]?["functionCall"]?["args"], ["input": "plain"])
    }

    // MARK: Thought signatures

    func testRememberedSignaturesAreReattachedAndTheSentinelFillsTheFirstCallOfEachTurn() {
        let r = request(messages: [
            user("go"),
            assistant([toolUse("toolu_1", "Bash"), toolUse("toolu_2", "Bash")]),
            user([toolResult("toolu_1", "1"), toolResult("toolu_2", "2")]),
            assistant([toolUse("toolu_3", "Read"), toolUse("toolu_4", "Read")]),
            user([toolResult("toolu_3", "3"), toolResult("toolu_4", "4")]),
        ])
        let contents = body(r, known: ["toolu_3": "c2lnMw==", "toolu_4": "c2lnNA=="])["contents"]?.asArray ?? []
        XCTAssertEqual(contents[1]["parts"], [call("toolu_1", "Bash", signature: sentinel), call("toolu_2", "Bash")])
        XCTAssertEqual(contents[3]["parts"], [call("toolu_3", "Read", signature: "c2lnMw=="),
                                              call("toolu_4", "Read", signature: "c2lnNA==")])
    }

    func testImplausibleRememberedSignatureIsReplacedByTheSentinel() {
        let r = request(messages: [user("go"), assistant([toolUse("toolu_1", "Bash")]),
                                   user([toolResult("toolu_1", "")])])
        let parts = body(r, known: ["toolu_1": "not base64 \n"])["contents"]?[1]?["parts"]
        XCTAssertEqual(parts, [call("toolu_1", "Bash", signature: sentinel)])
    }

    func testOwnThinkingSignatureIsAttachedToTheNextPartAndItsTextDropped() {
        let ownCall = GeminiThoughtSignature.encode("Q0FMTA==", backend: .apiKey)!
        let ownText = GeminiThoughtSignature.encode("VEVYVA==", backend: .apiKey)!
        let r = request(messages: [
            user("go"),
            assistant([["type": "thinking", "thinking": "plan", "signature": .string(ownCall)],
                       toolUse("toolu_1", "Bash")]),
            user([toolResult("toolu_1", "ok")]),
            assistant([["type": "thinking", "thinking": "done", "signature": .string(ownText)],
                       ["type": "text", "text": "All good."]]),
            user("thanks"),
        ])
        let contents = body(r)["contents"]?.asArray ?? []
        XCTAssertEqual(contents[1]["parts"], [call("toolu_1", "Bash", signature: "Q0FMTA==")])
        XCTAssertEqual(contents[3]["parts"], [["text": "All good.", "thoughtSignature": "VEVYVA=="]])
    }

    func testForeignThinkingIsDroppedAndNeverForwarded() {
        let claude = "EqQBCkgIBxABGAIiQL1lYmFyZm9v"
        let openAI = "mgr1.openai.gAAAAABfoo"
        let otherBackend = GeminiThoughtSignature.encode("T1RIRVI=", backend: .codeAssist)!
        let r = request(messages: [
            user("go"),
            assistant([["type": "thinking", "thinking": "a", "signature": .string(claude)],
                       ["type": "text", "text": "1"],
                       ["type": "thinking", "thinking": "b", "signature": .string(openAI)],
                       ["type": "text", "text": "2"],
                       ["type": "thinking", "thinking": "c", "signature": .string(otherBackend)],
                       toolUse("toolu_1", "Bash"),
                       ["type": "redacted_thinking", "data": "secret"]]),
            user([toolResult("toolu_1", "ok")]),
        ])
        let produced = body(r, backend: .apiKey)
        XCTAssertEqual(produced["contents"]?[1]?["parts"], [["text": "1"], ["text": "2"],
                                                            call("toolu_1", "Bash", signature: sentinel)])
        let text = produced.serializedString()
        for leaked in [claude, "gAAAAABfoo", "T1RIRVI=", "secret", "\"a\"", "\"b\""] {
            XCTAssertFalse(text.contains(leaked), leaked)
        }
    }

    func testSignatureEncodingRoundTripsAndRejectsGarbage() {
        let raw = "CiQBVKhc7+/abc=="
        let encoded = GeminiThoughtSignature.encode(raw, backend: .codeAssist)!
        XCTAssertTrue(encoded.hasPrefix("mgr1.gemini.ca."))
        XCTAssertFalse(encoded.dropFirst("mgr1.gemini.ca.".count).contains { "+/=".contains($0) })
        XCTAssertEqual(GeminiThoughtSignature.decode(encoded, backend: .codeAssist), raw)
        XCTAssertNil(GeminiThoughtSignature.decode(encoded, backend: .apiKey))
        XCTAssertNil(GeminiThoughtSignature.decode("mgr1.gemini.ca.%%%", backend: .codeAssist))
        XCTAssertNil(GeminiThoughtSignature.decode("mgr1.gemini.ca." + Data("has space".utf8).base64EncodedString(),
                                                   backend: .codeAssist))
        XCTAssertNil(GeminiThoughtSignature.encode("", backend: .apiKey))
        XCTAssertNil(GeminiThoughtSignature.encode("quote\"inside", backend: .apiKey))
    }

    // MARK: Tool declarations

    func testToolSchemaIsPassedThroughUnchangedAndServerToolsSkipped() {
        let schema: JSONValue = ["$schema": "http://json-schema.org/draft-07/schema#", "type": "object",
                                 "properties": ["command": ["type": "string"], "timeout": ["type": "number"]],
                                 "required": ["command"], "additionalProperties": false]
        let tools: JSONValue = [
            ["name": "Bash", "description": "Run a command", "input_schema": schema],
            ["type": "web_search_20250305", "name": "web_search", "max_uses": 5],
            ["name": "NoSchema"],
        ]
        let produced = body(request(messages: [user("hi")], extra: ["tools": tools]))
        XCTAssertEqual(produced["tools"], [["functionDeclarations": [
            ["name": "Bash", "description": "Run a command", "parametersJsonSchema": schema],
            ["name": "NoSchema", "parametersJsonSchema": ["type": "object", "properties": [:]]],
        ]]])
    }

    func testOnlyServerToolsMeansNoToolsAndNoToolConfig() {
        let tools: JSONValue = [["type": "web_search_20250305", "name": "web_search"]]
        let produced = body(request(messages: [user("hi")], extra: ["tools": tools, "tool_choice": ["type": "any"]]))
        XCTAssertNil(produced["tools"])
        XCTAssertNil(produced["toolConfig"])
    }

    func testSanitisedSchemaKeepsOnlyKeywordsGeminiDocuments() {
        let schema: JSONValue = [
            "$schema": "http://json-schema.org/draft-07/schema#", "$id": "x", "type": "object",
            "additionalProperties": false, "$defs": ["a": ["type": "string"]],
            "properties": [
                "path": ["type": "string", "description": "file", "minLength": 1, "$ref": "#/$defs/a"],
                "mode": ["type": ["string", "null"], "enum": ["r", "w"]],
                "kind": ["const": "fixed"],
                "count": ["type": "integer", "exclusiveMinimum": 0, "enum": [1, 2]],
                "tags": ["type": "array", "items": ["type": "string", "format": "uri", "pattern": "^h"]],
                "either": ["oneOf": [["type": "string"], ["type": "number", "multipleOf": 2]]],
            ],
            "required": ["path", "missing"],
        ]
        XCTAssertEqual(GeminiSchema.sanitized(schema), [
            "type": "object",
            "properties": [
                "path": ["type": "string", "description": "file", "minLength": 1],
                "mode": ["type": "string", "nullable": true, "enum": ["r", "w"]],
                "kind": ["enum": ["fixed"]],
                "count": ["type": "integer"],
                "tags": ["type": "array", "items": ["type": "string", "format": "uri", "pattern": "^h"]],
                "either": ["anyOf": [["type": "string"], ["type": "number"]]],
            ],
            "required": ["path"],
        ])
        XCTAssertEqual(GeminiSchema.sanitized("not an object"), ["type": "object", "properties": [:]])
    }

    func testSanitiseFlagAppliesTheFallbackToDeclarations() {
        let schema: JSONValue = ["$schema": "x", "type": "object", "properties": [:], "additionalProperties": false]
        let produced = body(request(messages: [user("hi")], extra: ["tools": [["name": "T", "input_schema": schema]]]),
                            sanitize: true)
        XCTAssertEqual(produced["tools"]?[0]?["functionDeclarations"]?[0]?["parametersJsonSchema"],
                       ["type": "object", "properties": [:]])
    }

    func testToolChoiceModesMapToFunctionCallingConfig() {
        let tools: JSONValue = [["name": "Bash", "input_schema": ["type": "object"]]]
        let cases: [(JSONValue, JSONValue)] = [
            (["type": "auto"], ["mode": "AUTO"]),
            (["type": "any"], ["mode": "ANY"]),
            (["type": "none"], ["mode": "NONE"]),
            (["type": "tool", "name": "Bash"], ["mode": "ANY", "allowedFunctionNames": ["Bash"]]),
        ]
        for (choice, expected) in cases {
            let produced = body(request(messages: [user("hi")], extra: ["tools": tools, "tool_choice": choice]))
            XCTAssertEqual(produced["toolConfig"], ["functionCallingConfig": expected], "\(choice)")
        }
        XCTAssertNil(body(request(messages: [user("hi")], extra: ["tools": tools]))["toolConfig"])
    }

    // MARK: Tool names

    func testValidNamesIncludingMCPNamesAreKept() {
        for name in ["Bash", "mcp__github__create_issue", "_private", "a.b:c-d", String(repeating: "x", count: 128)] {
            XCTAssertTrue(GeminiToolNames.isValid(name), name)
            XCTAssertEqual(GeminiToolNames.geminiName(for: name), name)
        }
    }

    func testInvalidNamesAreMappedDeterministicallyAndMappedBack() {
        let long = "mcp__" + String(repeating: "very_long_server_name_", count: 8) + "tool"
        let invalid = ["9lives", "mcp__my server__do it", "tool/with/slashes", "émoji🙂", long, ""]
        let names = GeminiToolNames(invalid + ["Bash"])
        var seen = Set<String>()
        for name in invalid {
            let mapped = names.gemini(name)
            XCTAssertTrue(GeminiToolNames.isValid(mapped), "\(name) -> \(mapped)")
            XCTAssertEqual(mapped, GeminiToolNames.geminiName(for: name), "deterministic")
            XCTAssertEqual(names.original(mapped), name)
            XCTAssertTrue(seen.insert(mapped).inserted, "distinct")
        }
        XCTAssertEqual(names.gemini("Bash"), "Bash")
        XCTAssertEqual(names.original("NotInTable"), "NotInTable")
        XCTAssertEqual(GeminiToolNames.geminiName(for: "a b"), GeminiToolNames.geminiName(for: "a b"))
        XCTAssertNotEqual(GeminiToolNames.geminiName(for: "a b"), GeminiToolNames.geminiName(for: "a/b"))
    }

    func testMappedNamesAreUsedInDeclarationsHistoryAndToolChoice() {
        let name = "mcp__my server__run"
        let mapped = GeminiToolNames.geminiName(for: name)
        let r = request(messages: [user("go"), assistant([toolUse("toolu_1", name)]),
                                   user([toolResult("toolu_1", "ok")])],
                        extra: ["tools": [["name": .string(name), "input_schema": ["type": "object"]]],
                                "tool_choice": ["type": "tool", "name": .string(name)]])
        let produced = body(r)
        XCTAssertEqual(produced["tools"]?[0]?["functionDeclarations"]?[0]?["name"], .string(mapped))
        XCTAssertEqual(produced["toolConfig"]?["functionCallingConfig"]?["allowedFunctionNames"], [.string(mapped)])
        XCTAssertEqual(produced["contents"]?[1]?["parts"]?[0]?["functionCall"]?["name"], .string(mapped))
        XCTAssertEqual(produced["contents"]?[2]?["parts"]?[0]?["functionResponse"]?["name"], .string(mapped))
        XCTAssertFalse(produced.serializedString().contains(name))
    }

    // MARK: Generation config

    func testSamplingSettingsAreCopiedAndLimitsClamped() {
        let r = parse(["model": "claude", "max_tokens": 200000, "temperature": 0.5, "top_p": 0.9, "top_k": 40,
                       "stop_sequences": ["a", "", "b", "c", "d", "e", "f"], "messages": [user("hi")]])
        let config = body(r)["generationConfig"]
        XCTAssertEqual(config?["maxOutputTokens"], 65536)
        XCTAssertEqual(config?["temperature"], 0.5)
        XCTAssertEqual(config?["topP"], 0.9)
        XCTAssertEqual(config?["topK"], 40)
        XCTAssertEqual(config?["stopSequences"], ["a", "b", "c", "d", "e"])
    }

    func testMissingSamplingSettingsAreOmitted() {
        let r = parse(["model": "claude", "messages": [user("hi")]])
        let config = body(r)["generationConfig"]?.asObject
        XCTAssertEqual(config?.keys, ["thinkingConfig"])
    }

    func testThinkingConfigFollowsTheModelFamily() {
        let enabled: JSONValue = ["type": "enabled", "budget_tokens": 50000]
        let small: JSONValue = ["type": "enabled", "budget_tokens": 10]
        let cases: [(JSONValue?, String, JSONValue)] = [
            (enabled, "gemini-2.5-pro", ["includeThoughts": true, "thinkingBudget": 24576]),
            (small, "gemini-2.5-flash", ["includeThoughts": true, "thinkingBudget": 128]),
            (["type": "adaptive"], "gemini-2.5-pro", ["includeThoughts": true, "thinkingBudget": 8192]),
            (["type": "enabled", "budget_tokens": 4000], "gemini-2.5-pro",
             ["includeThoughts": true, "thinkingBudget": 4000]),
            (enabled, "gemini-3-pro-preview", ["includeThoughts": true, "thinkingLevel": "HIGH"]),
            (["type": "adaptive"], "gemini-3-flash", ["includeThoughts": true, "thinkingLevel": "HIGH"]),
            (["type": "disabled"], "gemini-2.5-flash", ["includeThoughts": false, "thinkingBudget": 0]),
            (["type": "disabled"], "gemini-2.5-flash-lite", ["includeThoughts": false, "thinkingBudget": 0]),
            (["type": "disabled"], "gemini-2.5-pro", ["includeThoughts": false]),
            (nil, "gemini-3-pro-preview", ["includeThoughts": false]),
            (["type": "future_mode"], "gemini-2.5-pro", ["includeThoughts": false]),
        ]
        for (thinking, model, expected) in cases {
            var extra: JSONObject = [:]
            if let thinking { extra["thinking"] = thinking }
            let config = body(request(messages: [user("hi")], extra: extra), model: model)["generationConfig"]
            XCTAssertEqual(config?["thinkingConfig"], expected, "\(model) \(String(describing: thinking))")
        }
    }
}

import XCTest
@testable import ManagerKit

/// Fixtures mirror the shapes observed in real Claude Code transcripts (ids and text are synthetic).
private enum Fx {
    static func agentCall(_ toolUseId: String, at ts: String = "2026-12-15T10:00:00.000Z") -> String {
        #"{"type":"assistant","timestamp":"\#(ts)","message":{"content":[{"type":"tool_use","id":"\#(toolUseId)","name":"Agent","input":{"description":"x"}}]}}"#
    }
    static func asyncLaunchAck(_ toolUseId: String) -> String {
        #"{"type":"user","timestamp":"2026-12-15T10:00:00.100Z","toolUseResult":{"isAsync":true,"status":"async_launched"},"message":{"content":[{"type":"tool_result","tool_use_id":"\#(toolUseId)","content":"Async agent launched"}]}}"#
    }
    static func syncResult(_ toolUseId: String, error: Bool = false, at ts: String) -> String {
        #"{"type":"user","timestamp":"\#(ts)","toolUseResult":{"status":"completed"},"message":{"content":[{"type":"tool_result","tool_use_id":"\#(toolUseId)","is_error":\#(error),"content":"done"}]}}"#
    }
    static func notification(task: String, toolUseId: String, status: String, at ts: String) -> String {
        let body = "<task-notification>\\n<task-id>\(task)</task-id>\\n<tool-use-id>\(toolUseId)</tool-use-id>\\n<status>\(status)</status>\\n<summary>Agent \\\"x\\\" finished</summary>\\n</task-notification>"
        return #"{"type":"user","timestamp":"\#(ts)","message":{"content":"\#(body)"}}"#
    }
    static func text(_ role: String, _ text: String, at ts: String = "2026-12-15T10:00:01.000Z") -> String {
        #"{"type":"\#(role)","timestamp":"\#(ts)","isSidechain":true,"message":{"content":[{"type":"text","text":"\#(text)"}]}}"#
    }
    static func handback(_ msg: String) -> String {
        #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"hb","name":"SubagentHandback","input":{"message":"\#(msg)"}}]}}"#
    }
    static func untimedNotification(toolUseId: String) -> String {
        #"{"type":"api-request-blob","content":"<task-notification><tool-use-id>\#(toolUseId)</tool-use-id><status>completed</status><result>see handback</result></task-notification>"}"#
    }
    static func data(_ lines: [String]) -> Data { Data((lines.joined(separator: "\n") + "\n").utf8) }
}

final class ProcessTreeTests: XCTestCase {
    func testSubtreeIsBreadthFirstAndIncludesRoot() {
        let kids: [Int32: [Int32]] = [10: [11, 12], 11: [13], 12: [], 13: []]
        XCTAssertEqual(ProcessTree.subtree(of: 10) { kids[$0] ?? [] }, [10, 11, 12, 13])
    }

    func testSubtreeSurvivesCyclesAndBadPids() {
        let kids: [Int32: [Int32]] = [1: [2, 0, -5], 2: [1]]
        XCTAssertEqual(ProcessTree.subtree(of: 1) { kids[$0] ?? [] }, [1, 2])
    }

    func testLiveProcessQueries() {
        XCTAssertNotNil(ProcessTree.startTime(of: getpid()))
        XCTAssertNil(ProcessTree.startTime(of: 999_999))
        XCTAssertTrue(ProcessTree.liveChildren(of: 999_999).isEmpty)
    }
}

final class ClaudeFilesTests: XCTestCase {
    var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("cf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sessions"), withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func writeSession(pid: Int32, sessionId: String, startedAtMs: Double = 2_000_000_000_000) throws {
        let json = #"{"pid":\#(pid),"sessionId":"\#(sessionId)","cwd":"/tmp","startedAt":\#(startedAtMs),"newField":[1,2]}"#
        try Data(json.utf8).write(to: root.appendingPathComponent("sessions/\(pid).json"))
    }

    func testFindsSessionInSubtreeIgnoringUnknownKeys() throws {
        try writeSession(pid: 42, sessionId: "abc-123")
        let files = ClaudeFiles(root: root)
        let kids: [Int32: [Int32]] = [7: [42]]
        let rec = files.session(inSubtreeOf: 7, children: { kids[$0] ?? [] }, processStart: { _ in 1_000_000_000 })
        XCTAssertEqual(rec?.sessionId, "abc-123")
    }

    func testRejectsStaleRecordFromReusedPid() throws {
        // Session started at t=1000s but the process with that pid started later → not ours.
        try writeSession(pid: 42, sessionId: "abc", startedAtMs: 1_000_000)
        XCTAssertNil(ClaudeFiles(root: root).session(pid: 42, processStart: { _ in 5_000 }))
    }

    func testRejectsMismatchedPidAndUnsafeIds() throws {
        try Data(#"{"pid":1,"sessionId":"abc"}"#.utf8).write(to: root.appendingPathComponent("sessions/42.json"))
        XCTAssertNil(ClaudeFiles(root: root).session(pid: 42, processStart: { _ in nil }))
        try writeSession(pid: 43, sessionId: "../../etc")
        XCTAssertNil(ClaudeFiles(root: root).session(pid: 43, processStart: { _ in nil }))
        XCTAssertFalse(ClaudeFiles.isSafeID("a/b"))
        XCTAssertTrue(ClaudeFiles.isSafeID("22c52926-9fab-4c31-b32e-5fa621b324aa"))
    }

    func testLocatesTranscriptAndSubagents() throws {
        let proj = root.appendingPathComponent("projects/-some-slug")
        let sub = proj.appendingPathComponent("sess1/subagents")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data().write(to: proj.appendingPathComponent("sess1.jsonl"))
        try Data("{}".utf8).write(to: sub.appendingPathComponent("agent-a1.meta.json"))
        try Data().write(to: sub.appendingPathComponent("agent-a1.jsonl"))
        try Data().write(to: sub.appendingPathComponent("notes.txt"))

        let files = ClaudeFiles(root: root)
        let t = try XCTUnwrap(files.transcript(sessionId: "sess1"))
        XCTAssertEqual(t.lastPathComponent, "sess1.jsonl")
        let agents = ClaudeFiles.listSubagents(in: ClaudeFiles.subagentsDir(forTranscript: t))
        XCTAssertEqual(Array(agents.keys), ["a1"])
        XCTAssertNil(files.transcript(sessionId: "missing"))
    }
}

final class TranscriptIndexTests: XCTestCase {
    func testRecordsOwnersAndIgnoresAsyncLaunchAck() {
        let idx = TranscriptIndex()
        idx.ingest(data: Fx.data([Fx.agentCall("tu1"), Fx.asyncLaunchAck("tu1")]), owner: .orchestrator)
        XCTAssertEqual(idx.toolUseOwners["tu1"], [.orchestrator])
        XCTAssertNil(idx.completion(for: "tu1", in: .orchestrator), "launch ack must not count as completion")
    }

    func testNotificationOverridesResultAndParsesTags() {
        let idx = TranscriptIndex()
        idx.ingest(data: Fx.data([
            Fx.notification(task: "a1", toolUseId: "tu1", status: "completed", at: "2026-12-15T10:05:00.000Z"),
            Fx.syncResult("tu1", at: "2026-12-15T10:06:00.000Z"),
        ]), owner: .orchestrator)
        guard case .notification(let status, let summary, _)? = idx.completion(for: "tu1", in: .orchestrator)?.kind else {
            return XCTFail("expected notification")
        }
        XCTAssertEqual(status, "completed")
        XCTAssertEqual(summary, "Agent \"x\" finished")
    }

    func testUntimedDuplicateNotificationKeepsEarliestTime() {
        let idx = TranscriptIndex()
        idx.ingest(data: Fx.data([
            Fx.notification(task: "a1", toolUseId: "tu1", status: "completed", at: "2026-12-15T10:05:00.000Z"),
            Fx.untimedNotification(toolUseId: "tu1"),
        ]), owner: .orchestrator)
        XCTAssertNotNil(idx.completion(for: "tu1", in: .orchestrator)?.at)
        guard case .notification(_, _, let result)? = idx.completion(for: "tu1", in: .orchestrator)?.kind else { return XCTFail() }
        XCTAssertEqual(result, "see handback")
    }

    func testLogRecordsDoNotOverrideTimedResults() {
        let idx = TranscriptIndex()
        let blob = #"{"type":"api-request-blob","message":{"content":[{"type":"tool_result","tool_use_id":"tu1","is_error":true}]}}"#
        idx.ingest(data: Fx.data([Fx.syncResult("tu1", at: "2026-12-15T10:05:00.000Z"), blob]), owner: .orchestrator)
        XCTAssertEqual(idx.completion(for: "tu1", in: .orchestrator),
                       ToolCompletion(kind: .result(isError: false), at: ISO8601DateFormatter.frac("2026-12-15T10:05:00.000Z")))
    }

    func testPartialTrailingLineIsRetriedNextPass() {
        let idx = TranscriptIndex()
        let full = Fx.data([Fx.agentCall("tu1"), Fx.agentCall("tu2")])
        let cut = full.count - 10
        let used = idx.ingest(data: full.prefix(cut), owner: .orchestrator)
        XCTAssertEqual(idx.toolUseOwners.keys.sorted(), ["tu1"])
        idx.ingest(data: full.dropFirst(used), owner: .orchestrator)
        XCTAssertEqual(idx.toolUseOwners.keys.sorted(), ["tu1", "tu2"])
    }

    func testIncrementalFileReadsOnlyNewBytesAndHandlesTruncation() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ti-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try Fx.data([Fx.agentCall("tu1")]).write(to: url)
        let idx = TranscriptIndex()
        idx.ingest(fileAt: url, owner: .agent("a1"), chunkSize: 16) // tiny chunks: lines span reads
        XCTAssertEqual(idx.toolUseOwners["tu1"], [.agent("a1")])
        XCTAssertNotNil(idx.firstTimestamp["a1"])

        let h = try FileHandle(forWritingTo: url)
        try h.seekToEnd(); try h.write(contentsOf: Fx.data([Fx.agentCall("tu2")])); try h.close()
        idx.ingest(fileAt: url, owner: .agent("a1"))
        XCTAssertEqual(idx.toolUseOwners["tu2"], [.agent("a1")])

        try Fx.data([Fx.agentCall("tu3")]).write(to: url) // replaced with a shorter file
        idx.ingest(fileAt: url, owner: .agent("a1"))
        XCTAssertEqual(idx.toolUseOwners["tu3"], [.agent("a1")])
    }

    func testMalformedLinesAreSkipped() {
        let idx = TranscriptIndex()
        idx.ingest(data: Fx.data(["{not json \"tool_use\"", Fx.agentCall("tu1")]), owner: .orchestrator)
        XCTAssertEqual(idx.toolUseOwners["tu1"], [.orchestrator])
    }
}

final class AgentGraphTests: XCTestCase {
    /// Orchestrator spawns A (background, completed) and B (foreground, live); B spawns C (live);
    /// orchestrator also spawned F (foreground, failed) and U (finished, no end event).
    private func sample() -> AgentGraph {
        let idx = TranscriptIndex()
        idx.ingest(data: Fx.data([
            Fx.agentCall("tuA", at: "2026-12-15T10:00:30.000Z"), Fx.asyncLaunchAck("tuA"),
            Fx.agentCall("tuB", at: "2026-12-15T10:00:10.000Z"),
            Fx.agentCall("tuF", at: "2026-12-15T10:00:40.000Z"), Fx.agentCall("tuU", at: "2026-12-15T10:00:50.000Z"),
            Fx.syncResult("tuF", error: true, at: "2026-12-15T10:03:00.000Z"),
            Fx.notification(task: "A", toolUseId: "tuA", status: "completed", at: "2026-12-15T10:02:00.000Z"),
        ]), owner: .orchestrator)
        idx.ingest(data: Fx.data([Fx.text("user", "go", at: "2026-12-15T10:00:30.000Z")]), owner: .agent("A"))
        idx.ingest(data: Fx.data([Fx.text("user", "go", at: "2026-12-15T10:00:10.000Z"), Fx.agentCall("tuC")]), owner: .agent("B"))
        idx.ingest(data: Fx.data([Fx.text("user", "go", at: "2026-12-15T10:00:20.000Z")]), owner: .agent("C"))
        let metas: [String: SubagentMeta] = [
            "A": SubagentMeta(agentType: "Explore", description: "a", toolUseId: "tuA", spawnDepth: 1, finished: true),
            "B": SubagentMeta(agentType: "Plan", description: "b", toolUseId: "tuB", spawnDepth: 1, finished: false),
            "C": SubagentMeta(agentType: "Explore", description: "c", toolUseId: "tuC", spawnDepth: 2, finished: false),
            "F": SubagentMeta(toolUseId: "tuF", spawnDepth: 1),
            "U": SubagentMeta(toolUseId: "tuU", spawnDepth: 1, finished: true),
        ]
        return AgentGraph.build(metas: metas, index: idx)
    }

    func testParentsAndEndStates() {
        let g = sample()
        XCTAssertNil(g.nodes["A"]?.parentId)
        XCTAssertEqual(g.nodes["C"]?.parentId, "B")
        XCTAssertEqual(g.nodes["A"]?.end, .completed)
        XCTAssertEqual(g.nodes["A"]?.summary, "Agent \"x\" finished")
        XCTAssertEqual(g.nodes["A"]?.duration, 90)
        XCTAssertEqual(g.nodes["F"]?.end, .failed)
        XCTAssertEqual(g.nodes["U"]?.end, .unknown)
        XCTAssertNil(g.nodes["B"]?.end)
        XCTAssertEqual(g.liveCount, 2)
        XCTAssertEqual(g.closedCount, 3)
    }

    func testLiveViewDropsClosedAndFullViewKeepsThem() {
        let g = sample()
        let live = g.view(includeClosed: false)
        XCTAssertEqual(Set(live.entries.keys), ["B", "C"])
        XCTAssertEqual(live.children[AgentGraph.rootID], ["B"])
        XCTAssertEqual(live.children["B"], ["C"])
        let full = g.view(includeClosed: true)
        XCTAssertEqual(Set(full.entries.keys), ["A", "B", "C", "F", "U"])
        XCTAssertEqual(full.children[AgentGraph.rootID]?.prefix(2), ["B", "A"], "ordered by start time")
    }

    func testLiveChildOfClosedParentIsMarkedInLiveViewButKeepsRealEdge() {
        var g = sample()
        g.nodes["B"]?.end = .stopped
        let live = g.view(includeClosed: false)
        XCTAssertEqual(live.entries["C"]?.displayParent, AgentGraph.rootID)
        XCTAssertEqual(live.entries["C"]?.parentClosed, true)
        let full = g.view(includeClosed: true)
        XCTAssertEqual(full.entries["C"]?.displayParent, "B")
        XCTAssertEqual(full.entries["C"]?.parentClosed, false)
    }

    func testLineage() {
        XCTAssertEqual(sample().lineage(of: "C").map(\.id), ["C", "B"])
        XCTAssertEqual(sample().lineage(of: "nope").map(\.id), [])
    }

    func testCyclesAreBroken() {
        let idx = TranscriptIndex()
        idx.ingest(data: Fx.data([Fx.agentCall("tuX")]), owner: .agent("Y"))
        idx.ingest(data: Fx.data([Fx.agentCall("tuY")]), owner: .agent("X"))
        let g = AgentGraph.build(metas: ["X": SubagentMeta(toolUseId: "tuX"), "Y": SubagentMeta(toolUseId: "tuY")], index: idx)
        XCTAssertLessThanOrEqual(g.lineage(of: "X").count, 2)
        XCTAssertFalse(g.view(includeClosed: true).positions.isEmpty)
    }

    /// Forks copy their parent's history, so the parent's Agent call also appears in the fork's file.
    func testForkResolvesParentDespiteCopiedHistory() {
        let idx = TranscriptIndex()
        idx.ingest(data: Fx.data([Fx.agentCall("tuP", at: "2026-12-15T10:00:00.000Z")]), owner: .orchestrator)
        idx.ingest(data: Fx.data([Fx.text("user", "go", at: "2026-12-15T10:00:01.000Z"),
                                  Fx.agentCall("tuK", at: "2026-12-15T10:00:30.000Z")]), owner: .agent("P"))
        // Fork's file starts with the parent's copied history (old timestamp), including the call that spawned it.
        idx.ingest(data: Fx.data([Fx.text("user", "go", at: "2026-12-15T10:00:01.000Z"),
                                  Fx.agentCall("tuK", at: "2026-12-15T10:00:30.000Z")]), owner: .agent("K"))
        // The fork's own file also holds a placeholder result for its spawning call; it must be ignored.
        idx.ingest(data: Fx.data([Fx.syncResult("tuK", at: "2026-12-15T10:00:31.000Z")]), owner: .agent("K"))
        let metasNoHint: [String: SubagentMeta] = [
            "P": SubagentMeta(toolUseId: "tuP", spawnDepth: 1),
            "K": SubagentMeta(toolUseId: "tuK", isFork: true, spawnDepth: 2),
        ]
        let g = AgentGraph.build(metas: metasNoHint, index: idx)
        XCTAssertEqual(g.nodes["K"]?.parentId, "P", "self must not be chosen as parent")
        XCTAssertEqual(g.nodes["K"]?.startedAt, ISO8601DateFormatter.frac("2026-12-15T10:00:30.000Z"),
                       "start = spawning call, not copied history")
        XCTAssertNil(g.nodes["K"]?.end, "placeholder result in the fork's own file is not its end")

        var withHint = metasNoHint
        withHint["X"] = SubagentMeta(toolUseId: "tuX", spawnDepth: 1)
        withHint["K"]?.parentAgentId = "X"
        XCTAssertEqual(AgentGraph.build(metas: withHint, index: idx).nodes["K"]?.parentId, "X", "parentAgentId wins")
    }

    func testStatusMapping() {
        XCTAssertEqual(AgentGraph.endState(forStatus: "Completed"), .completed)
        XCTAssertEqual(AgentGraph.endState(forStatus: "killed"), .stopped)
        XCTAssertEqual(AgentGraph.endState(forStatus: "failed"), .failed)
        XCTAssertEqual(AgentGraph.endState(forStatus: "weird"), .unknown)
    }
}

final class TreeLayoutTests: XCTestCase {
    func testParentsCentredOnChildrenAndDeterministic() {
        let kids = ["r": ["a", "b"], "a": ["a1", "a2"]]
        let p = TreeLayout.layout(root: "r", children: kids)
        XCTAssertEqual(p["a1"], .init(depth: 2, row: 0))
        XCTAssertEqual(p["a2"], .init(depth: 2, row: 1))
        XCTAssertEqual(p["a"], .init(depth: 1, row: 0.5))
        XCTAssertEqual(p["b"], .init(depth: 1, row: 2))
        XCTAssertEqual(p["r"], .init(depth: 0, row: 1.25))
        XCTAssertEqual(p, TreeLayout.layout(root: "r", children: kids))
    }

    func testEmptyAndCyclicInput() {
        XCTAssertEqual(TreeLayout.layout(root: "r", children: [:])["r"], .init(depth: 0, row: 0))
        let p = TreeLayout.layout(root: "r", children: ["r": ["a"], "a": ["r", "a"]])
        XCTAssertEqual(p.count, 2)
    }
}

private extension ISO8601DateFormatter {
    static func frac(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s)
    }
}

final class TranscriptReaderTests: XCTestCase {
    func testFinalReportPrefersHandback() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tr-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try Fx.data([Fx.text("assistant", "the report"), Fx.handback("handed back"), Fx.text("assistant", "Now done.")]).write(to: url)
        XCTAssertEqual(TranscriptReader.finalReport(of: url), "handed back")
    }

    func testTailAndLastAssistantText() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tr-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try Fx.data([
            Fx.text("user", "do it"),
            Fx.agentCall("tu1"),
            Fx.text("assistant", "final answer"),
            #"{"type":"attachment"}"#,
        ]).write(to: url)
        let tail = TranscriptReader.tail(of: url)
        XCTAssertEqual(tail.map(\.text), ["do it", "→ Agent", "final answer"])
        XCTAssertEqual(TranscriptReader.finalReport(of: url), "final answer")
        // Reading only the last few bytes must drop the partial first line, not crash.
        XCTAssertLessThanOrEqual(TranscriptReader.tail(of: url, maxBytes: 40).count, 1)
    }
}

final class AgentControlTests: XCTestCase {
    func testSanitizeStripsControlAndFormatCharsAndNewlines() {
        let evil = "ok\u{1b}[2J\nrm -rf ~\r\u{7}\u{202e}x\u{200b}y\t z"
        let s = AgentControl.sanitize(evil)
        XCTAssertFalse(s.unicodeScalars.contains { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format })
        XCTAssertFalse(s.contains("\n") || s.contains("\r") || s.contains("\u{1b}"))
        XCTAssertEqual(s, "ok[2J rm -rf ~ xy z")
    }

    func testSanitizeCapsLength() {
        XCTAssertEqual(AgentControl.sanitize(String(repeating: "a", count: 50), max: 10), "aaaaaaaaaa…")
    }

    func testStopPromptIsOneSanitizedLineFollowedByEnter() throws {
        let keys = try XCTUnwrap(AgentControl.keystrokes(for: .stop(agentId: "a6ed1054", agentType: "fork", description: "Map\nadtest\u{1b}]0;x\u{7}")))
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys[1], "\r")
        XCTAssertTrue(keys[0].contains("a6ed1054"))
        XCTAssertFalse(keys[0].unicodeScalars.contains { $0.properties.generalCategory == .control })
    }

    func testMessageRequiresTextAndPlainId() {
        XCTAssertNil(AgentControl.keystrokes(for: .message(agentId: "a1", agentType: nil, text: " \n\t ")))
        XCTAssertNil(AgentControl.keystrokes(for: .message(agentId: "a1;rm", agentType: nil, text: "hi")))
        XCTAssertNil(AgentControl.keystrokes(for: .stop(agentId: "", agentType: nil, description: nil)))
        XCTAssertEqual(AgentControl.keystrokes(for: .message(agentId: "a1", agentType: nil, text: "hi"))?.first,
                       "Send this message to subagent a1 and tell me its reply: hi")
    }

    func testInterruptIsEscOnly() {
        XCTAssertEqual(AgentControl.keystrokes(for: .interrupt), ["\u{1b}"])
        XCTAssertNotNil(AgentControl.preview(for: .interrupt))
    }
}

import AppKit
import ManagerKit

/// Agent-tree lifecycle against a fake `~/.claude` (never the user's real one):
/// a session record naming a new terminal's own shell pid stands in for a running `claude`.
extension SelfTest {
    static func agentTreeChecks(_ tiles: TilesViewController) async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("manager-selftest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = AgentTreeMonitor.filesForNewTerminals
        AgentTreeMonitor.filesForNewTerminals = ClaudeFiles(root: root)
        defer { AgentTreeMonitor.filesForNewTerminals = saved }

        tiles.splitRight(nil)
        guard let id = tiles.focused, let pane = tiles.panes[id] as? TermPane, let agents = pane.agents else {
            return check("agent tree: new terminal has an attachment", false)
        }
        let pid = pane.terminalView.process.shellPid
        let sid = "selftest-\(UUID().uuidString.prefix(8))"
        let fm = FileManager.default
        let sessions = root.appendingPathComponent("sessions")
        let subagents = root.appendingPathComponent("projects/-selftest/\(sid)/subagents")
        let transcript = root.appendingPathComponent("projects/-selftest/\(sid).jsonl")
        do {
            try fm.createDirectory(at: sessions, withIntermediateDirectories: true)
            try fm.createDirectory(at: subagents, withIntermediateDirectories: true)
            let now = Date().timeIntervalSince1970 * 1000 + 5000
            try Data(#"{"pid":\#(pid),"sessionId":"\#(sid)","startedAt":\#(now)}"#.utf8)
                .write(to: sessions.appendingPathComponent("\(pid).json"))
            try line(#"{"type":"assistant","timestamp":"2026-01-01T00:00:00.000Z","message":{"content":[{"type":"tool_use","id":"tuS","name":"Agent","input":{}}]}}"#)
                .write(to: transcript)
            try Data(#"{"agentType":"Explore","description":"selftest agent","toolUseId":"tuS","spawnDepth":1,"finished":false}"#.utf8)
                .write(to: subagents.appendingPathComponent("agent-s1.meta.json"))
            try line(#"{"type":"assistant","timestamp":"2026-01-01T00:00:01.000Z","message":{"content":[{"type":"text","text":"working"}]}}"#)
                .write(to: subagents.appendingPathComponent("agent-s1.jsonl"))
        } catch {
            return check("agent tree: fixture written (\(error))", false)
        }

        await step(2.5)
        check("agent tree: button appears for a session with a subagent", !agents.button.isHidden)
        check("agent tree: one live agent", agents.snapshot?.graph.liveCount == 1)

        let note = #"{"type":"user","timestamp":"2026-01-01T00:01:00.000Z","message":{"content":"<task-notification><tool-use-id>tuS</tool-use-id><status>completed</status><summary>done</summary></task-notification>"}}"#
        append(line(note), to: transcript)
        await step(2.5)
        check("agent tree: finished agent leaves the live count", agents.snapshot?.graph.liveCount == 0)
        check("agent tree: closed agent still findable", agents.snapshot?.graph.nodes["s1"]?.end == .completed)
        check("agent tree: button stays while closed agents exist", !agents.button.isHidden)

        try? fm.removeItem(at: sessions.appendingPathComponent("\(pid).json"))
        await step(2.5)
        check("agent tree: orchestrator exit marks the tree ended", agents.snapshot?.orchestratorEnded == true)
        check("agent tree: ended tree still shown", !agents.button.isHidden)

        tiles.closePane(nil)
        await step(0.5)
    }

    private static func line(_ s: String) -> Data { Data((s + "\n").utf8) }

    private static func append(_ data: Data, to url: URL) {
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: data)
        try? h.close()
    }
}

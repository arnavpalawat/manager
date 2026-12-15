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

        // Controls, while the agent is live. Capture PTY writes instead of typing into the real shell.
        var typed: [String] = []
        agents.sendToTerminal = { typed.append($0) }
        agents.open(nil)
        await step(0.4)
        if let panel = agents.panel {
            nodes(in: panel.view).first { $0.id == "s1" }?.onClick?("s1")
            panel.testStage(stop: true)
            check("controls: stop is staged, not sent", panel.testConfirmVisible && typed.isEmpty)
            panel.sendPending(nil)
            await step(0.4)
            check("controls: stop types one request line then Enter",
                  typed.count == 2 && typed[0].hasPrefix("Stop subagent s1") && typed[1] == "\r")
            typed.removeAll()
            panel.testStage(stop: false, message: "  ")
            panel.sendPending(nil)
            check("controls: empty message is refused", typed.isEmpty && panel.testStatus.contains("message"))
            panel.testStage(stop: false, message: "wrap up\nnow")
            panel.sendPending(nil)
            await step(0.4)
            check("controls: message is sent as a single line", typed.first?.contains("wrap up now") == true && typed.count == 2)
            typed.removeAll()
            panel.testStage(stop: false)
            panel.sendPending(nil)
            check("controls: interrupt sends Esc", typed == ["\u{1b}"])
            typed.removeAll()
        } else {
            check("controls: panel opened", false)
        }
        agents.panel.map { _ in agents.open(nil) } // toggle closed
        check("controls: panel closes", await waitUntil(2) { !agents.isPanelOpen })

        let note = #"{"type":"user","timestamp":"2026-01-01T00:01:00.000Z","message":{"content":"<task-notification><tool-use-id>tuS</tool-use-id><status>completed</status><summary>done</summary></task-notification>"}}"#
        append(line(note), to: transcript)
        await step(2.5)
        check("agent tree: finished agent leaves the live count", agents.snapshot?.graph.liveCount == 0)
        check("agent tree: closed agent still findable", agents.snapshot?.graph.nodes["s1"]?.end == .completed)
        check("agent tree: button stays while closed agents exist", !agents.button.isHidden)

        // Panel: live view hides the closed agent; "Show closed" brings it back as a ghost.
        agents.open(nil)
        await step(0.4)
        check("agent tree: panel opens", agents.isPanelOpen)
        if let panelView = agents.panel?.view {
            check("agent tree: live view shows only the orchestrator", nodes(in: panelView).count == 1)
            (find(in: panelView) { ($0 as? NSButton)?.title == "Show closed" } as? NSButton)?.performClick(nil)
            await step(0.4)
            let all = nodes(in: panelView)
            check("agent tree: show closed adds the ghost node", all.count == 2 && all.first { $0.id == "s1" }.map { $0.alphaValue < 1 } == true)
            all.first { $0.id == "s1" }?.onClick?("s1")
            await step(0.6)
            let text = (find(in: panelView) { $0 is NSTextView } as? NSTextView)?.string ?? ""
            check("agent tree: detail shows end state", text.contains("Status: completed"))
            check("agent tree: detail shows the agent's report", text.contains("working"))

            // Clicking the orchestrator focuses its terminal.
            tiles.focusPane(number: 1)
            all.first { $0.id == AgentGraph.rootID }?.onClick?(AgentGraph.rootID)
            await step(0.4)
            check("agent tree: orchestrator click focuses its tile", tiles.focused == id)
            check("agent tree: orchestrator click closes the panel", await waitUntil(2) { !agents.isPanelOpen })
        } else {
            check("agent tree: panel has a view", false)
        }

        try? fm.removeItem(at: sessions.appendingPathComponent("\(pid).json"))
        await step(2.5)
        check("agent tree: orchestrator exit marks the tree ended", agents.snapshot?.orchestratorEnded == true)
        check("agent tree: ended tree still shown", !agents.button.isHidden)
        check("controls: nothing is sent once the orchestrator has exited",
              agents.perform(.interrupt) == .notRunning && typed.isEmpty)

        tiles.closePane(nil)
        await step(0.5)
    }

    /// Poll instead of a fixed sleep: popover close animations, shell startup, etc. vary in length.
    static func waitUntil(_ seconds: Double, _ cond: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if cond() { return true }
            await step(0.1)
        }
        return cond()
    }

    private static func nodes(in view: NSView) -> [AgentNodeView] {
        var out: [AgentNodeView] = []
        func walk(_ v: NSView) { if let n = v as? AgentNodeView { out.append(n) }; v.subviews.forEach(walk) }
        walk(view)
        return out
    }

    private static func find(in view: NSView, _ match: (NSView) -> Bool) -> NSView? {
        if match(view) { return view }
        for s in view.subviews { if let f = find(in: s, match) { return f } }
        return nil
    }

    private static func line(_ s: String) -> Data { Data((s + "\n").utf8) }

    private static func append(_ data: Data, to url: URL) {
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: data)
        try? h.close()
    }
}

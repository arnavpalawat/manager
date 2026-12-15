import AppKit
import ManagerKit

extension SelfTest {
    /// Model dropdowns, launch files, shell integration and the queued live switch.
    /// The live switch runs against a stub process named `claude` and a Claude screen drawn
    /// straight into the emulator, so no real Claude session (or account) is involved.
    static func modelChecks(_ tiles: TilesViewController) async {
        let coord = ModelCoordinator.shared
        let originalGlobal = coord.global
        defer { coord.setGlobal(originalGlobal) }

        check("toolbar has the Claude model dropdown",
              tiles.view.window?.toolbar?.items.contains { $0.itemIdentifier == MainToolbar.modelItem } == true)
        guard let term = tiles.focused.flatMap({ tiles.panes[$0] as? TermPane }), let model = term.model else {
            return check("focused terminal has a model attachment", false)
        }
        check("model dropdown sits in the terminal's status bar", term.statusBar.accessory === model.view)

        let file = coord.runtime.modelFile(for: term.paneID)
        func launchFile() -> String? { try? String(contentsOf: file, encoding: .utf8) }
        let integrated = ShellIntegration.supports(shell: TermPane.loginShell)

        if integrated {
            term.terminalView.send(txt: "whence -w claude\n")
            await step(0.8)
            check("shell has the claude() launcher function", screenText(term).contains("claude: function"))
            check("launch file holds the global choice", launchFile() == LaunchConfig(orchestrator: coord.global).fileContents)

            coord.setGlobal(.named("haiku"))
            check("global change rewrites the launch file", launchFile() == "model=haiku\n")
            check("pane dropdown shows the global choice",
                  model.popup.menu?.item(withTag: ModelAttachment.globalTag)?.title == "Global · Haiku")
            model.setOverride(.named("sonnet"))
            check("pane choice rewrites the launch file", launchFile() == "model=sonnet\n")
            coord.setGlobal(.named("opus"))
            check("global change leaves an overridden pane alone", launchFile() == "model=sonnet\n")
            model.setOverride(nil)
            check("clearing the pane choice follows global again", launchFile() == "model=opus\n")
            check("no claude running → nothing queued", model.pending == nil && !coord.isRetrying)
        } else {
            print("SKIP  shell integration checks ($SHELL is not zsh)")
        }

        // A second terminal's launch file goes away with it.
        tiles.splitRight(nil)
        await step(0.6)
        if let extra = tiles.focused.flatMap({ tiles.panes[$0] as? TermPane }), extra !== term {
            let extraFile = coord.runtime.modelFile(for: extra.paneID)
            check("new terminal gets a launch file", !integrated || FileManager.default.fileExists(atPath: extraFile.path))
            tiles.close(extra.paneID)
            check("closing a terminal removes its launch file", !FileManager.default.fileExists(atPath: extraFile.path))
        }
        tiles.focus(term.paneID)

        await liveSwitchChecks(term, model)
    }

    private static func liveSwitchChecks(_ term: TermPane, _ model: ModelAttachment) async {
        guard let stub = buildClaudeStub() else {
            return print("SKIP  live switch checks (no C compiler to build a stub `claude`)")
        }
        defer { try? FileManager.default.removeItem(atPath: (stub as NSString).deletingLastPathComponent) }
        var sent: [String] = []
        let realSend = model.sendToTerminal
        model.sendToTerminal = { sent.append($0) }
        defer { model.sendToTerminal = realSend }

        // By path, so the shell function doesn't wrap it.
        term.terminalView.send(txt: "'\(stub)'\n")
        let up = await waitUntil(3) { model.claudeState() == .foreground }
        check("stub claude detected as the foreground process", up)
        guard up else { return }

        drawClaude(term, box: "❯ ", footer: "  ⏵⏵ auto mode on · esc to interrupt")
        model.setOverride(.named("sonnet"))
        await step(0.6)
        check("busy session: switch is queued, nothing typed", model.pending == .named("sonnet") && sent.isEmpty)
        check("busy session: retry loop running", ModelCoordinator.shared.isRetrying)
        check("queued indicator shown", !model.queuedLabel.isHidden)

        drawClaude(term, box: "❯ my draft", footer: "  ⏵⏵ auto mode on")
        _ = await waitUntil(2) { sent.count == 3 }
        check("idle with a draft: stash, command, Enter as separate writes",
              sent == [ModelSwitchPlan.stashKey, "/model sonnet", "\r"])
        check("switch dequeued after sending", model.pending == nil && model.queuedLabel.isHidden)

        sent.removeAll()
        term.terminalView.feed(text: "\u{1b}[2J\u{1b}[H Do you want to proceed?\r\n ❯ 1. Yes\r\n   2. No\r\n")
        model.setOverride(.named("haiku"))
        await step(1.0)
        check("dialog on screen: nothing typed", sent.isEmpty && model.pending == .named("haiku"))

        term.terminalView.send(txt: "\u{3}") // ^C the stub
        let gone = await waitUntil(3) { model.pending == nil }
        check("session ended: queued switch dropped", gone && sent.isEmpty)
        let stopped = await waitUntil(2) { !ModelCoordinator.shared.isRetrying }
        check("retry loop stops when nothing is queued", stopped)

        model.setOverride(nil)
        term.terminalView.send(txt: "clear\n")
        await step(0.4)
    }

    /// Clear the screen and draw Claude Code's prompt box (local display only, not the PTY).
    private static func drawClaude(_ term: TermPane, box: String, footer: String) {
        let rule = String(repeating: "─", count: 40)
        term.terminalView.feed(text: "\u{1b}[2J\u{1b}[H Claude Code\r\n\r\n\(rule)\r\n\(box)\r\n\(rule)\r\n\(footer)\r\n")
    }

    /// A native binary named `claude` that just waits (scripts report their interpreter's name,
    /// and copied system binaries are killed by code signing).
    private static func buildClaudeStub() -> String? {
        let dir = NSTemporaryDirectory() + "selftest-claude-\(getpid())"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let src = dir + "/stub.c", bin = dir + "/claude"
        try? "#include <unistd.h>\nint main(void) { for (;;) pause(); }\n".write(toFile: src, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        p.arguments = ["-o", bin, src]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        return p.terminationStatus == 0 ? bin : nil
    }

    private static func screenText(_ term: TermPane) -> String {
        ModelAttachment.screenRows(of: term.terminalView).map { $0.map(\.text).joined() }.joined(separator: "\n")
    }

    private static func waitUntil(_ seconds: Double, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if cond() { return true }
            await step(0.1)
        }
        return cond()
    }
}

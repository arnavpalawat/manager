import AppKit
import ManagerKit

extension SelfTest {
    /// Model dropdowns, launch files, shell integration and the queued live switch.
    /// The live switch runs against a stub process named `claude` and a Claude screen drawn
    /// straight into the emulator, so no real Claude session (or account) is involved.
    static func modelChecks(_ tiles: TilesViewController) async {
        let coord = ModelCoordinator.shared
        let originalProfiles = coord.profiles, originalGlobal = coord.global
        defer { coord.setProfiles(originalProfiles) }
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
            check("launch file holds the global choice", launchFile() == coord.launchConfig(for: coord.global).fileContents)

            coord.setGlobal(.model("haiku"))
            check("global change rewrites the launch file", launchFile() == "model=haiku\n")
            check("pane dropdown shows the global choice",
                  model.popup.menu?.item(withTag: ModelMenu.globalTag)?.title == "Global · Haiku")
            model.setOverride(.model("sonnet"))
            check("pane choice rewrites the launch file", launchFile() == "model=sonnet\n")
            coord.setGlobal(.model("opus"))
            check("global change leaves an overridden pane alone", launchFile() == "model=sonnet\n")
            model.setOverride(nil)
            check("clearing the pane choice follows global again", launchFile() == "model=opus\n")
            check("no claude running → nothing queued", model.pending == nil && !coord.isRetrying)

            // Profiles
            var set = coord.profiles
            let cheap = ModelProfile(name: "SelfTest Cheap", orchestrator: .named("sonnet"), subagent: .named("haiku"),
                                     forceSubagent: true, fallback: ["haiku"])
            set.upsert(cheap)
            coord.setProfiles(set)
            check("toolbar lists a new profile", toolbarTitles(tiles).contains("SelfTest Cheap"))
            check("pane dropdown lists a new profile", model.popup.itemTitles.contains("SelfTest Cheap"))
            coord.setGlobal(.profile(cheap.id))
            check("profile writes main, subagent, force and fallback",
                  launchFile() == "model=sonnet\nsubagent=haiku\nsubagent_force=1\nfallback=haiku\n")
            var edited = cheap
            edited.subagent = .named("sonnet")
            set.upsert(edited)
            coord.setProfiles(set)
            check("editing the profile rewrites the launch file",
                  launchFile() == "model=sonnet\nsubagent=sonnet\nsubagent_force=1\nfallback=haiku\n")
            set.remove(cheap.id)
            coord.setProfiles(set)
            check("deleting the selected profile falls back to Default",
                  coord.global == .default && launchFile() == coord.launchConfig(for: .default).fileContents)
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

        editorChecks()
        await usageChecks(tiles, term)
        await liveSwitchChecks(term, model)
    }

    /// Runs the generated status-line script exactly as Claude Code would (JSON on stdin,
    /// the terminal's env), then checks the ledger, the toolbar label and the pane's status text.
    private static func usageChecks(_ tiles: TilesViewController, _ term: TermPane) async {
        let coord = ModelCoordinator.shared
        check("toolbar has the usage label",
              tiles.view.window?.toolbar?.items.contains { $0.itemIdentifier == MainToolbar.usageItem } == true)
        guard let usage = coord.usage else { return check("usage monitor running", false) }
        let saved = usage.ledger
        defer { usage.restore(saved) }

        let rt = coord.runtime
        let future = Date().timeIntervalSince1970 + 3600
        let session = "selftest-\(getpid())"
        func snapshot(cost: Double, tokens: Int) -> String {
            #"{"session_id":"\#(session)","cost":{"total_cost_usd":\#(cost)},"#
            + #""context_window":{"total_input_tokens":\#(tokens),"total_output_tokens":0},"#
            + #""rate_limits":{"five_hour":{"used_percentage":54,"resets_at":\#(future)},"#
            + #""seven_day":{"used_percentage":28,"resets_at":\#(future + 86400)}}}"#
        }
        let env = [ShellIntegration.usageFileKey: rt.usageFile(for: term.paneID).path,
                   ShellIntegration.statusFileKey: rt.statusFile(for: term.paneID).path, "PATH": "/usr/bin:/bin"]
        let before = usage.ledger.costUSD
        let printed = runStatusLine(rt.statusLineScript.path, stdin: snapshot(cost: 1.25, tokens: 1000), env: env)
        _ = await waitUntil(2) { usage.ledger.costUSD > before }
        check("status line prints the pane's status text", printed?.isEmpty == false)
        check("status-line snapshot reaches the usage ledger", abs(usage.ledger.costUSD - before - 1.25) < 1e-9)
        _ = runStatusLine(rt.statusLineScript.path, stdin: snapshot(cost: 2.0, tokens: 1500), env: env)
        _ = await waitUntil(2) { usage.ledger.costUSD > before + 1.25 }
        check("only the session's increase is added", abs(usage.ledger.costUSD - before - 2.0) < 1e-9)
        let label = (tiles.view.window?.toolbar?.items.first { $0.itemIdentifier == MainToolbar.usageItem }?.view
                     as? NSTextField)?.stringValue ?? ""
        check("toolbar shows plan limits and today", label.hasPrefix("5h 54% · 7d 28% · today $"))
        let status = (try? String(contentsOf: rt.statusFile(for: term.paneID), encoding: .utf8)) ?? ""
        check("pane status line shows profile and limits", status.hasSuffix(" · 5h 54% · 7d 28%"))
        try? FileManager.default.removeItem(at: rt.usageFile(for: term.paneID))
    }

    private static func runStatusLine(_ path: String, stdin: String, env: [String: String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.environment = env
        let input = Pipe(), out = Pipe()
        p.standardInput = input
        p.standardOutput = out
        guard (try? p.run()) != nil else { return nil }
        input.fileHandleForWriting.write(Data(stdin.utf8))
        try? input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// The editor's validation and save, without presenting it modally.
    private static func editorChecks() {
        let editor = ProfileEditorController(profiles: ModelCoordinator.shared.profiles)
        _ = editor.view
        var saved: ProfileSet?
        editor.onSave = { saved = $0 }
        check("editor opens on Default with name locked", !editor.nameField.isEnabled)
        editor.addProfile()
        editor.nameField.stringValue = "Edited"
        editor.mainBox.stringValue = "not a model!"
        editor.fieldChanged(nil)
        check("editor refuses an invalid model name", !editor.saveButton.isEnabled)
        editor.mainBox.stringValue = "opus"
        editor.fallbackBoxes[0].stringValue = "sonnet"
        editor.fieldChanged(nil)
        check("editor accepts a valid one", editor.saveButton.isEnabled)
        editor.save(nil)
        let p = saved?.profiles.first { $0.name == "Edited" }
        check("editor saves the new profile", p?.orchestrator == .named("opus") && p?.fallback == ["sonnet"])
        editor.removeSelected()
    }

    private static func toolbarTitles(_ tiles: TilesViewController) -> [String] {
        let item = tiles.view.window?.toolbar?.items.first { $0.itemIdentifier == MainToolbar.modelItem }
        return (item?.view as? NSPopUpButton)?.itemTitles ?? []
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
        model.setOverride(.model("sonnet"))
        await step(0.6)
        check("busy session: switch is queued, nothing typed", model.pending == .named("sonnet") && sent.isEmpty)
        check("busy session: retry loop running", ModelCoordinator.shared.isRetrying)
        check("queued indicator shown", !model.queuedLabel.isHidden)

        drawClaude(term, box: "❯ my draft", footer: "  ⏵⏵ auto mode on")
        _ = await waitUntil(2) { sent.count == 3 }
        check("idle with a draft: stash, command, Enter as separate writes",
              sent == [ModelSwitchPlan.stashKey, "/model sonnet", "\r"])
        check("switch dequeued after sending", model.pending == nil && model.queuedLabel.isHidden)

        // A profile with the same main model but another subagent model: launch-only change.
        sent.removeAll()
        var set = ModelCoordinator.shared.profiles
        let same = ModelProfile(name: "SelfTest Same Main", orchestrator: .named("sonnet"), subagent: .named("haiku"))
        set.upsert(same)
        ModelCoordinator.shared.setProfiles(set)
        drawClaude(term, box: "❯ ", footer: "  ⏵⏵ auto mode on")
        model.setOverride(.profile(same.id))
        await step(0.8)
        check("subagent-only change types nothing into a live session", sent.isEmpty && model.pending == nil)
        // Leave the profile before deleting it (deleting a profile in use falls back to Default,
        // which is a main-model change and would be typed).
        model.setOverride(.model("sonnet"))
        set.remove(same.id)
        ModelCoordinator.shared.setProfiles(set)
        await step(0.5) // let any chunked writes land before the next check
        check("leaving a profile with the same main model types nothing", sent.isEmpty)

        sent.removeAll()
        term.terminalView.feed(text: "\u{1b}[2J\u{1b}[H Do you want to proceed?\r\n ❯ 1. Yes\r\n   2. No\r\n")
        model.setOverride(.model("haiku"))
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

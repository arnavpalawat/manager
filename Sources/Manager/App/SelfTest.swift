import AppKit
import Darwin
import ManagerKit

/// In-process UI smoke test, run with `Manager --selftest`.
/// Drives real actions against the live window, prints PASS/FAIL lines, exits non-zero on failure.
/// Exists because UI automation from outside needs Accessibility permissions.
@MainActor
enum SelfTest {
    static var isRequested: Bool { CommandLine.arguments.contains("--selftest") }

    private static var failures = 0

    static func run(main: MainSplitViewController, keys: KeyDispatcher) {
        let tiles = main.tiles
        Task { @MainActor in
            await step(0.8) // let the first shell spawn
            check("starts with one pane", tiles.panes.count == 1)
            check("one shell process", childCount() == 1)
            let firstTerm = tiles.panes.values.first as? TermPane
            check("terminal has an agent-tree attachment", firstTerm?.agents != nil)
            check("no agents button on a plain shell", firstTerm?.agents?.button.isHidden ?? false)

            tiles.splitRight(nil)
            await step(0.5)
            check("split right → 2 panes", tiles.panes.count == 2)
            check("panes side by side, no overlap", framesValid(tiles))

            tiles.splitDown(nil)
            await step(0.5)
            check("split down → 3 panes", tiles.panes.count == 3)
            check("three shell processes", childCount() == 3)
            check("frames valid after nested split", framesValid(tiles))

            weak let closedPane = tiles.focused.flatMap { tiles.panes[$0] } as? TermPane
            weak let closedTerminal = closedPane?.terminalView
            check("captured the pane being closed", closedPane != nil && closedTerminal != nil)
            tiles.closePane(nil)
            await step(0.8)
            check("close → 2 panes", tiles.panes.count == 2)
            check("closed pane's shell is gone", childCount() == 2)
            check("closed pane is deallocated", closedPane == nil)
            check("closed terminal view is deallocated", closedTerminal == nil)
            check("focus moved to a live pane", tiles.focused.map { tiles.panes[$0] != nil } ?? false)

            // Remaining layout: two panes. Navigation hotkeys.
            if let leaves = tiles.tree?.leaves, leaves.count == 2 {
                tiles.focusPane(number: 1)
                check("⌘1 focuses first pane", tiles.focused == leaves[0])
                tiles.focusPane(number: 9)
                check("⌘9 out of range is a no-op", tiles.focused == leaves[0])
                let (a, b) = (leaves[0], leaves[1])
                let dir: Direction = isSideBySide(tiles, a, b) ? .right : .down
                tiles.focusNeighbor(dir)
                check("focus neighbour moves focus", tiles.focused == b)
                // Re-applying an unchanged tree/pane set (what every focus change does)
                // must not invalidate the tile layout.
                tiles.view.layoutSubtreeIfNeeded()
                let passes = tiles.layoutPasses
                tiles.reapplyForTesting()
                tiles.view.layoutSubtreeIfNeeded()
                check("re-applying an unchanged layout doesn't relayout panes", tiles.layoutPasses == passes)
                tiles.swapWithNeighbor(dir == .right ? .left : .up)
                check("swap reorders panes", tiles.tree?.leaves == [b, a])
                check("focus follows swapped pane", tiles.focused == b)
                check("frames valid after swap", framesValid(tiles))
            } else {
                check("expected two panes before navigation checks", false)
            }

            await dragChecks(tiles)
            await keyChecks(tiles, keys)
            await tabChecks(tiles, keys)
            await editingChecks(tiles, keys)
            await shortcutsChecks(tiles.view.window, keys)
            await agentTreeChecks(tiles)
            await modelChecks(tiles)
            await explorerChecks(main.explorer)
            await explorerClickChecks(main.explorer)
            await rootPickerChecks(main)
            await editorKeyChecks(main.explorer.viewer, tiles, keys)

            let repo = FileManager.default.currentDirectoryPath
            main.setSessionRoot(repo)
            tiles.splitRight(nil)
            await step(0.8)
            check("new terminal starts in session root", tiles.sessionRoot == repo
                  && (tiles.panes[tiles.focused!] as? TermPane)?.spec.cwd == repo)
            check("explorer re-rooted to session root", main.explorer.tree.rootPath == repo)

            // Git tile
            let before = tiles.panes.count
            let focusBefore = tiles.focused
            tiles.toggleGitTile(nil)
            await step(1.0)
            let branch = GitRepo.status(repo)?.branch ?? "?"
            check("⌘G adds a git tile", tiles.panes.count == before + 1 && tiles.gitPane != nil)
            check("⌘G keeps focus in the terminal", tiles.focused == focusBefore)
            check("git tile shows current branch '\(branch)'", tiles.gitPane?.renderedText.contains("⎇ " + branch) == true)
            check("git tile draws a commit graph", (tiles.gitPane?.graphItemCount ?? 0) > 0)
            if let name = GitRepo.status(repo)?.branch {
                check("git graph marks HEAD's branch '\(name)'", tiles.gitPane?.renderedText.contains("[✓ " + name) == true)
            }

            // Live refresh via FSEvents.
            let probe = "selftest-probe-\(getpid()).tmp"
            FileManager.default.createFile(atPath: repo + "/" + probe, contents: Data())
            await step(1.5)
            check("git tile picks up a new untracked file live", tiles.gitPane?.renderedText.contains(probe) == true)
            try? FileManager.default.removeItem(atPath: repo + "/" + probe)
            await step(1.5)
            check("git tile drops it when deleted", tiles.gitPane?.renderedText.contains(probe) == false)

            // Writes inside gitignored dirs (build output) must not trigger git status.
            let runs = RepoMonitor.shared.statusRuns
            let noise = repo + "/.build/selftest-noise-\(getpid())"
            for i in 0..<20 { FileManager.default.createFile(atPath: noise + "-\(i)", contents: Data()) }
            await step(1.5)
            check("build-dir writes don't run git status", RepoMonitor.shared.statusRuns == runs)
            for i in 0..<20 { try? FileManager.default.removeItem(atPath: noise + "-\(i)") }

            // Real cwd tracking (kernel), badges, and git tile following the focused terminal.
            if let term = tiles.focused.flatMap({ tiles.panes[$0] as? TermPane }) {
                let realRepo = realpathString(repo)
                check("terminal cwd read from kernel", term.cwd == realRepo)
                check("terminal badge shows branch", term.statusBar.gitText.contains(branch))

                let other = NSTemporaryDirectory() + "selftest-other-\(getpid())"
                try? FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
                _ = ProcessRunner.run(ProcessRunner.gitPath, ["init", "-q", "-b", "otherbranch"], cwd: other)
                let realOther = realpathString(other)

                term.terminalView.send(txt: "cd '\(other)'\n")
                await step(2.5)
                check("cwd follows `cd` within ~1s", term.cwd == realOther)
                check("badge follows into the other repo", term.statusBar.gitText.contains("otherbranch"))
                check("git tile follows the focused terminal's repo",
                      tiles.gitPane?.repoRoot == realOther)

                tiles.togglePinGitTile(nil)
                term.terminalView.send(txt: "cd /\n")
                await step(2.5)
                check("outside any repo: badge is empty", term.repoRoot == nil && term.statusBar.gitText.isEmpty)
                check("pinned git tile stays on its repo", tiles.gitPane?.repoRoot == realOther)
                tiles.togglePinGitTile(nil)
                check("unpinned: falls back to the session repo", tiles.gitPane?.repoRoot == realRepo)

                term.terminalView.send(txt: "cd '\(repo)'\n")
                await step(2.5)
                try? FileManager.default.removeItem(atPath: other)
                await summaryChecks(term)
                await dashboardChecks(tiles, failing: term)
                await configChecks(tiles)
                await notifyChecks(tiles, term: term)
                await haikuChecks(tiles)
            } else {
                check("focused pane is a terminal", false)
            }

            tiles.toggleGitTile(nil)
            check("⌘G again removes it", tiles.gitPane == nil && tiles.panes.count == before)
            let termRepos = Set(tiles.panes.values.compactMap { ($0 as? TermPane)?.repoRoot })
            check("only repos terminals are in stay watched", RepoMonitor.shared.watchedRoots == termRepos)

            // Idle: once output stops, the poller must switch itself off (no wakeups).
            // Shells may print late (async prompts), so wait for suspension and then check it
            // happened within the activity window (+ tick and leeway slack) of the last output.
            let terms = tiles.panes.values.compactMap { $0 as? TermPane }
            let deadline = Date().addingTimeInterval(25)
            while !ActivityPoller.shared.isSuspended && Date() < deadline { await step(0.25) }
            let quietFor = CFAbsoluteTimeGetCurrent() - (terms.map(\.activity.last).max() ?? 0)
            let window = ActivityPoller.shared.activeWindow
            check(String(format: "activity poller suspends when idle (%.1fs after last output)", quietFor),
                  ActivityPoller.shared.isSuspended && quietFor < window + 2.5)
            // After the idle check: these produce terminal output.
            await changesChecks(tiles)
            await step(0.3)
            await workspaceChecks(main)

            await explorerWidthChecks(main)
            print(failures == 0 ? "SELFTEST OK" : "SELFTEST FAILED (\(failures))")
            fflush(stdout)
            tiles.shutdown()
            exit(failures == 0 ? 0 : 1)
        }
    }

    static func realpathString(_ p: String) -> String {
        guard let r = realpath(p, nil) else { return p }
        defer { free(r) }
        return String(cString: r)
    }

    /// Run from the repo root (make selftest): the explorer should list it with gitignore dimming.
    static func explorerChecks(_ explorerVC: ExplorerViewController) async {
        let explorer = explorerVC.tree
        let repo = FileManager.default.currentDirectoryPath
        let before = explorer.rootItems.map(\.entry.path)
        explorer.setRoot(repo)
        check("listing happens off the main thread", explorer.rootItems.map(\.entry.path) == before)
        await explorer.settled()
        let byName = Dictionary(uniqueKeysWithValues: explorer.rootItems.map { ($0.entry.name, $0.entry) })
        check("explorer lists Sources/", byName["Sources"]?.isDirectory == true)
        check("explorer hides .git", byName[".git"] == nil)
        check("explorer dims gitignored .build", byName[".build"]?.isIgnored == true)
        if let sources = explorer.rootItems.first(where: { $0.entry.name == "Sources" }) {
            explorer.setExpanded(sources, true)
            await explorer.settled()
            weak let child = sources.children?.first
            check("expanded folder lists children", child != nil)
            explorer.setExpanded(sources, false)
            check("collapsed folder's children are deallocated", child == nil)
        }
        check("explorer lists folders first",
              explorer.rootItems.prefix { $0.entry.isDirectory }.count
                  == explorer.rootItems.filter(\.entry.isDirectory).count)

        explorerVC.viewer.open(repo + "/README.md")
        await explorerVC.viewer.settled()
        check("viewer shows README text", explorerVC.viewer.displayedText.hasPrefix("# Manager"))
        explorerVC.showQuickOpen(nil)
        explorerVC.quickOpen.setQuery("layouttree")
        let top = explorerVC.quickOpen.currentResults.first ?? ""
        check("⌘P ranks LayoutTree.swift first", top.hasSuffix("LayoutTree.swift"))
        check("⌘P excludes gitignored .build", !explorerVC.quickOpen.currentResults.contains { $0.hasPrefix(".build") })
        explorerVC.quickOpen.close()
        check("⌘P frees its index on close", explorerVC.quickOpen.currentResults.isEmpty)

        explorerVC.viewer.open(repo + "/Package.swift")
        await explorerVC.viewer.settled()
        check("viewer highlights Swift keywords", explorerVC.viewer.colorOfFirst("import") == Theme.syntax(.keyword))

        // Rapid clicks: only the last request may land, whatever order loads finish in.
        explorerVC.viewer.open(repo + "/README.md")
        explorerVC.viewer.open(repo + "/Package.swift")
        await explorerVC.viewer.settled()
        check("viewer shows the last-clicked file", explorerVC.viewer.displayedText.hasPrefix("// swift-tools-version"))

        let wide = NSTemporaryDirectory() + "selftest-\(getpid())-wide.txt"
        FileManager.default.createFile(atPath: wide, contents: Data((String(repeating: "x", count: 400) + "\nshort\n").utf8))
        explorerVC.viewer.open(wide)
        await explorerVC.viewer.settled()
        check("viewer doesn't wrap long lines",
              explorerVC.viewer.documentWidth >= 400 * CodeViewerViewController.font.maximumAdvancement.width)
        try? FileManager.default.removeItem(atPath: wide)

        let bin = NSTemporaryDirectory() + "selftest-\(getpid()).bin"
        FileManager.default.createFile(atPath: bin, contents: Data([0x7f, 0x45, 0x00, 0x01]))
        explorerVC.viewer.open(bin)
        await explorerVC.viewer.settled()
        check("viewer refuses binary", explorerVC.viewer.displayedText.contains("Binary"))
        try? FileManager.default.removeItem(atPath: bin)
        explorerVC.viewer.open(repo + "/.build/debug/Manager") // multi-MB executable
        await explorerVC.viewer.settled()
        check("viewer refuses oversized file", explorerVC.viewer.displayedText.contains("too large"))
        check("non-text placeholder is read-only", !explorerVC.viewer.isEditableForTesting)

        await editorChecks(explorerVC.viewer)
    }

    /// Edit → undo/redo → ⌘S on a 0600 .env.* file, through the real text view and menu actions.
    static func editorChecks(_ viewer: CodeViewerViewController) async {
        let fm = FileManager.default
        let dir = NSTemporaryDirectory() + "selftest-editor-\(getpid())"
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: dir) }
        let env = dir + "/.env.local"
        fm.createFile(atPath: env, contents: Data("# c\nA=1\n".utf8), attributes: [.posixPermissions: 0o600])

        viewer.open(env)
        await viewer.settled()
        check("editor: text file is editable", viewer.isEditableForTesting)
        check("editor: .env.* highlights comments", viewer.colorOfFirst("# c") == Theme.syntax(.comment))
        check("editor: freshly opened file is clean", !viewer.hasUnsavedChanges && !viewer.headerText.hasPrefix("●"))

        viewer.typeForTesting("B=\"x\"\n")
        check("editor: typing marks unsaved", viewer.hasUnsavedChanges && viewer.headerText.hasPrefix("● "))
        // The menu reaches NSWindow.undo:, which undoes the first responder's manager. Sent to the
        // window directly because it isn't key during a self-test run (no first-responder chain).
        let window = viewer.view.window
        NSApp.sendAction(Selector(("undo:")), to: window, from: nil)
        check("editor: Edit ▸ Undo reverts the edit", viewer.displayedText == "# c\nA=1\n" && !viewer.hasUnsavedChanges)
        NSApp.sendAction(Selector(("redo:")), to: window, from: nil)
        check("editor: Edit ▸ Redo reapplies it", viewer.displayedText == "# c\nA=1\nB=\"x\"\n")

        check("editor: save succeeds", viewer.save())
        check("editor: save writes exact bytes",
              fm.contents(atPath: env) == Data("# c\nA=1\nB=\"x\"\n".utf8))
        check("editor: save keeps 0600 permissions",
              (try? fm.attributesOfItem(atPath: env))?[.posixPermissions] as? Int == 0o600)
        check("editor: saved file is clean", !viewer.hasUnsavedChanges && !viewer.headerText.hasPrefix("●"))
        check("editor: leaving a clean file needs no prompt", viewer.confirmLeavingUnsavedChanges())

        // The no-wrap container is sized on load; a longer typed line must grow it, not wrap.
        viewer.typeForTesting(String(repeating: "y", count: 300))
        check("editor: typed long line widens the document, no wrap",
              viewer.documentWidth >= 300 * CodeViewerViewController.font.maximumAdvancement.width)
        NSApp.sendAction(Selector(("undo:")), to: window, from: nil) // leave it clean: no save prompt later
        check("editor: undo of long line leaves file clean", !viewer.hasUnsavedChanges)

        // While a load is pending the outgoing file is frozen, so no edit can be lost to the swap.
        viewer.open(dir + "/missing")
        check("editor: outgoing file is read-only while the next one loads", !viewer.isEditableForTesting)
        await viewer.settled()
        check("editor: header and content land together", viewer.headerText.hasSuffix("/missing")
              && viewer.displayedText.contains("Cannot read"))
    }

    static func check(_ name: String, _ ok: Bool) {
        print("\(ok ? "PASS" : "FAIL")  \(name)")
        if !ok { failures += 1 }
    }

    /// Poll `cond` until it holds or `seconds` pass; prefer this to fixed sleeps, which flake under load.
    static func waitUntil(_ seconds: Double, _ cond: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if cond() { return true }
            await step(0.1)
        }
        return cond()
    }

    static func step(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
    }

    /// Pane views must lie inside the container and not overlap each other.
    static func framesValid(_ tiles: TilesViewController) -> Bool {
        let bounds = tiles.view.bounds
        let frames = tiles.panes.values.filter { $0.superview != nil }.map(\.frame) // active tab only
        guard frames.allSatisfy({ $0.width > 10 && $0.height > 10 && bounds.contains($0) }) else { return false }
        for i in frames.indices {
            for j in frames.indices where j > i {
                if frames[i].intersection(frames[j]).width > 0.5 && frames[i].intersection(frames[j]).height > 0.5 {
                    return false
                }
            }
        }
        return true
    }

    static func isSideBySide(_ tiles: TilesViewController, _ a: PaneID, _ b: PaneID) -> Bool {
        guard let fa = tiles.panes[a]?.frame, let fb = tiles.panes[b]?.frame else { return false }
        return abs(fa.minY - fb.minY) < 1
    }

    /// Number of live direct children of this process (the shells).
    /// Live shell children of this process. Only shells are counted: short-lived helpers
    /// (git check-ignore from off-main explorer listing, git status…) may be alive at any moment.
    static func childCount() -> Int {
        var pids = [pid_t](repeating: 0, count: 256)
        let n = Int(max(0, proc_listchildpids(getpid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))))
        let shell = ((ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh") as NSString).lastPathComponent
        return pids.prefix(n).filter { Introspect.name(of: $0) == shell }.count
    }
}

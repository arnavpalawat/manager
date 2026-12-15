import AppKit
import ManagerKit

/// Self-test checks for terminal busy tracking, change attribution and the Changes tile.
/// Runs after the idle-poller check, since these checks produce terminal output.
extension SelfTest {
    static func changesChecks(_ tiles: TilesViewController) async {
        await busyChecks(tiles)
        await repoMonitorChangeChecks()
        await attributionChecks(tiles)
        await changesTileChecks(tiles)
    }

    /// The Changes tile tiles like any other pane and releases its subscription on close.
    static func changesTileChecks(_ tiles: TilesViewController) async {
        let before = tiles.panes.count
        let observers = tiles.vcs.observerCount
        tiles.newChangesPane(nil)
        await step(0.3)
        let pane = tiles.focused.flatMap { tiles.panes[$0] } as? ChangesPane
        check("changes tile: ⇧⌘G opens it as a focused tile", pane != nil && tiles.panes.count == before + 1)
        check("changes tile: frames valid", framesValid(tiles))
        check("changes tile: subscribed to the tracker", tiles.vcs.observerCount == observers + 1)
        tiles.closePane(nil)
        await step(0.3)
        check("changes tile: close removes it and unsubscribes",
              tiles.panes.count == before && tiles.vcs.observerCount == observers)
    }

    /// End-to-end attribution in a scratch repo, driven through a live terminal.
    static func attributionChecks(_ tiles: TilesViewController) async {
        guard let term = tiles.focused.flatMap({ tiles.panes[$0] as? TermPane }) else { return }
        let dir = makeScratchRepo(files: ["a.txt": "a\n", "pre.txt": "p\n"])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try? "dirty\n".write(toFile: dir + "/pre.txt", atomically: true, encoding: .utf8)
        let real = realpathString(dir)

        let tracker = VCSTracker()
        tracker.activityProvider = { tiles.terminalActivity() }
        tracker.start(sessionRoot: dir)
        defer { tracker.stop() }
        check("attribution: tracks the scratch repo (canonical root)",
              await waitUntil(5) { tracker.state == .tracking(root: real) && tracker.attributor != nil })
        check("attribution: dirty-at-start file is unobserved",
              tracker.attributor?.grouped(order: []).map(\.key) == [.unobserved])

        // Builtins only: no fork, so only the Return keypress marks this terminal active.
        // Type the text programmatically, but press Return as a real key event through the
        // app's event queue: that's the path a user's keypress takes.
        let home = term.cwd ?? NSHomeDirectory()
        tiles.focus(term.paneID)
        term.terminalView.send(txt: "builtin cd '\(dir)' && echo x >> a.txt")
        await step(0.2)
        check("attribution: Return key event was delivered", postReturnKey(to: term))
        check("attribution: silent command is credited to its terminal",
              await waitUntil(8) { tracker.attributor?.records["a.txt"]?.owners == [term.paneID] })

        await step(ChangeAttributor(repoRoot: "/", baseline: []).grace + 1)
        let runs = RepoMonitor.shared.statusRuns
        await step(1.5)
        check("attribution: idle repo runs no git status", RepoMonitor.shared.statusRuns == runs)

        try? "ext\n".write(toFile: dir + "/ext.txt", atomically: false, encoding: .utf8)
        check("attribution: write with every terminal idle is external",
              await waitUntil(5) { tracker.attributor?.records["ext.txt"]?.external == true })

        // A Changes view on this tracker lists the write under the terminal's label.
        let view = ChangesPane(tracker: tracker, label: { tiles.paneLabel($0) },
                               order: { tiles.tree?.leaves ?? [] }, onFocusPane: { tiles.focus($0) })
        let group = view.rows.first {
            if case .group(.terminal(term.paneID), let title, _) = $0.kind { return title.hasPrefix("Terminal ") }
            return false
        }
        check("changes tile: grouped row for the terminal, labelled", group?.children.isEmpty == false)
        view.setMode(.timeline)
        check("changes tile: timeline lists the write", view.rows.contains {
            if case .event(let e) = $0.kind { return e.path == "a.txt" }
            return false
        })
        view.shutdown()

        _ = ProcessRunner.run(ProcessRunner.gitPath,
                              ["-c", "user.name=selftest", "-c", "user.email=selftest@example.invalid",
                               "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false",
                               "commit", "-qam", "commit"], cwd: dir)
        check("attribution: committed files drop out, timeline kept",
              await waitUntil(5) {
                  let a = tracker.attributor
                  return a?.records["a.txt"] == nil && a?.baseline["pre.txt"] == nil
                      && a?.timeline.contains { $0.path == "a.txt" } == true
              })
        term.terminalView.send(txt: "builtin cd '\(home)'\r")
    }

    /// A throwaway repo under /var (really /private/var), to exercise path canonicalisation.
    static func makeScratchRepo(files: [String: String]) -> String {
        let dir = NSTemporaryDirectory() + "selftest-changes-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let git = { (args: [String]) in
            _ = ProcessRunner.run(ProcessRunner.gitPath,
                                  ["-c", "user.name=selftest", "-c", "user.email=selftest@example.invalid",
                                   "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false"] + args, cwd: dir)
        }
        git(["init", "-q"])
        for (name, text) in files { try? text.write(toFile: dir + "/" + name, atomically: true, encoding: .utf8) }
        git(["add", "."])
        git(["commit", "-qm", "init"])
        return dir
    }

    /// RepoMonitor change subscriptions: paths, a snapshot after every run, file-level only while needed.
    static func repoMonitorChangeChecks() async {
        let dir = makeScratchRepo(files: ["a.txt": "a\n"])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let real = realpathString(dir)
        final class Owner {}
        let statusOwner = Owner(), changeOwner = Owner()
        var paths: [String] = []
        var snapshots: [(GitStatus?, Date)] = []

        RepoMonitor.shared.subscribe(dir, owner: statusOwner) { _ in }
        check("monitor: plain subscription is directory-level", RepoMonitor.shared.isFileLevel(dir) == false)
        RepoMonitor.shared.subscribeChanges(dir, owner: changeOwner, .init(
            paths: { paths += $0 }, snapshot: { snapshots.append(($0, $1)) }))
        check("monitor: change subscription switches to file-level", RepoMonitor.shared.isFileLevel(dir) == true)
        _ = await waitUntil(5) { !snapshots.isEmpty }

        try? "b\n".write(toFile: dir + "/a.txt", atomically: false, encoding: .utf8)
        check("monitor: delivers the changed file's canonical path",
              await waitUntil(5) { paths.contains(real + "/a.txt") })
        check("monitor: snapshot shows it, taken after the write was observed",
              await waitUntil(5) { snapshots.last?.0?.pathChanges.map(\.path) == ["a.txt"] })

        // Same status again: plain subscribers aren't told, change subscribers still get the run.
        let before = snapshots.count
        try? "c\n".write(toFile: dir + "/a.txt", atomically: false, encoding: .utf8)
        check("monitor: unchanged status still yields a snapshot", await waitUntil(5) { snapshots.count > before })

        RepoMonitor.shared.unsubscribe(dir, owner: changeOwner)
        check("monitor: back to directory-level without change subscribers",
              RepoMonitor.shared.isFileLevel(dir) == false)
        RepoMonitor.shared.unsubscribe(dir, owner: statusOwner)
        check("monitor: unwatched once unsubscribed", !RepoMonitor.shared.watchedRoots.contains(dir))
    }

    /// Post a real Return keyDown to the terminal's window (passes local monitors, then the view).
    static func postReturnKey(to term: TermPane) -> Bool {
        guard let window = term.window,
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil,
                                           characters: "\r", charactersIgnoringModifiers: "\r",
                                           isARepeat: false, keyCode: 36)
        else { return false }
        window.makeKeyAndOrderFront(nil)
        NSApp.postEvent(event, atStart: false)
        return true
    }

    static func busyChecks(_ tiles: TilesViewController) async {
        guard let term = tiles.focused.flatMap({ tiles.panes[$0] as? TermPane }) else {
            check("busy: focused pane is a terminal", false)
            return
        }
        check("busy: shell cwd is canonical",
              await waitUntil(5) { term.busy.snapshot().cwds.first == term.cwd })
        // The user's shell may still be running its rc files; typed input waits until it's done.
        term.terminalView.send(txt: "sleep 2\r")
        check("busy: running command is busy",
              await waitUntil(8) { term.busy.snapshot().openBusySince != nil })
        check("busy: window closes when the command ends",
              await waitUntil(5) {
                  let s = term.busy.snapshot()
                  return s.openBusySince == nil && s.busyWindows.contains { $0.upperBound > $0.lowerBound }
              })
    }
}

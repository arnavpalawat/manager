import AppKit
import ManagerKit

/// Self-test checks for terminal busy tracking, change attribution and the Changes tile.
/// Runs after the idle-poller check, since these checks produce terminal output.
extension SelfTest {
    static func changesChecks(_ tiles: TilesViewController) async {
        await busyChecks(tiles)
        await repoMonitorChangeChecks()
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

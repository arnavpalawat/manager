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

    static func run(main: MainSplitViewController) {
        let tiles = main.tiles
        Task { @MainActor in
            await step(0.8) // let the first shell spawn
            check("starts with one pane", tiles.panes.count == 1)
            check("one shell process", childCount() == 1)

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
                tiles.swapWithNeighbor(dir == .right ? .left : .up)
                check("swap reorders panes", tiles.tree?.leaves == [b, a])
                check("focus follows swapped pane", tiles.focused == b)
                check("frames valid after swap", framesValid(tiles))
            } else {
                check("expected two panes before navigation checks", false)
            }

            await explorerChecks(main.explorer)
            await step(0.3)

            print(failures == 0 ? "SELFTEST OK" : "SELFTEST FAILED (\(failures))")
            fflush(stdout)
            tiles.shutdown()
            exit(failures == 0 ? 0 : 1)
        }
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
        check("viewer shows README text", explorerVC.viewer.displayedText.hasPrefix("# Manager"))
        explorerVC.viewer.open(repo + "/Package.swift")
        check("viewer highlights Swift keywords", explorerVC.viewer.colorOfFirst("import") == Theme.syntax(.keyword))

        let bin = NSTemporaryDirectory() + "selftest-\(getpid()).bin"
        FileManager.default.createFile(atPath: bin, contents: Data([0x7f, 0x45, 0x00, 0x01]))
        explorerVC.viewer.open(bin)
        check("viewer refuses binary", explorerVC.viewer.displayedText.contains("Binary"))
        try? FileManager.default.removeItem(atPath: bin)
        explorerVC.viewer.open(repo + "/.build/debug/Manager") // multi-MB executable
        check("viewer refuses oversized file", explorerVC.viewer.displayedText.contains("too large"))
    }

    static func check(_ name: String, _ ok: Bool) {
        print("\(ok ? "PASS" : "FAIL")  \(name)")
        if !ok { failures += 1 }
    }

    static func step(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
    }

    /// Pane views must lie inside the container and not overlap each other.
    static func framesValid(_ tiles: TilesViewController) -> Bool {
        let bounds = tiles.view.bounds
        let frames = tiles.panes.values.map(\.frame)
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
    static func childCount() -> Int {
        var pids = [pid_t](repeating: 0, count: 256)
        let n = proc_listchildpids(getpid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return Int(max(0, n))
    }
}

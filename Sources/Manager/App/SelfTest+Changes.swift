import AppKit
import ManagerKit

/// Self-test checks for terminal busy tracking, change attribution and the Changes tile.
/// Runs after the idle-poller check, since these checks produce terminal output.
extension SelfTest {
    static func changesChecks(_ tiles: TilesViewController) async {
        await busyChecks(tiles)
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

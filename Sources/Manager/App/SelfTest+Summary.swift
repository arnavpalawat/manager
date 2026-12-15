import AppKit
import ManagerKit

/// Self-test checks for foreground-job tracking and terminal summaries.
extension SelfTest {
    static func summaryChecks(_ term: TermPane) async {
        term.terminalView.send(txt: "sleep 3\n")
        await step(1.5)
        check("foreground job detected: 'sleep 3'", term.foreground?.command == "sleep 3")
        await step(3.0)
        let done = term.lastFinished
        check("job end detected when the shell regains the terminal", term.foreground == nil && done?.command == "sleep 3")
        check(String(format: "job duration measured (~3s, got %.1fs)", done?.duration ?? -1),
              (2.0...4.8).contains(done?.duration ?? -1))
    }
}

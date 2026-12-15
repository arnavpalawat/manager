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
              (2.8...3.4).contains(done?.duration ?? -1))
        await waitFor(3) { term.status.headline == "sleep 3 finished in 3s" }
        check("summary: finished job '\(term.status.headline)'", term.status.headline == "sleep 3 finished in 3s")

        // Dev server announcing a port.
        term.terminalView.send(txt: #"sh -c 'echo "  Local:   http://localhost:4321/"; sleep 4'"# + "\n")
        await waitFor(4) { term.status.state == .serving }
        check("summary: dev server serving :4321 ('\(term.status.headline)')",
              term.status.state == .serving && term.status.port == 4321)
        check("status bar shows the summary", term.statusBar.summaryText.contains("serving :4321"))
        await waitFor(6) { term.foreground == nil }

        // Prompt waiting for input (needs a real process; `read` alone is a shell builtin).
        term.terminalView.send(txt: #"sh -c 'printf "Overwrite config? [y/N] "; read answer'"# + "\n")
        await waitFor(4) { term.status.state == .waiting }
        check("summary: waiting for input", term.status.state == .waiting && term.status.needsAttention)
        term.terminalView.send(txt: "n\n")
        await waitFor(4) { term.foreground == nil }

        // A failing command, judged after it exits.
        term.terminalView.send(txt: #"sh -c 'sleep 2.5; echo "src/a.ts:1:7: error TS2304: Cannot find name x"; exit 1'"# + "\n")
        await waitFor(6) { term.foreground == nil && term.status.state == .failed }
        check("summary: failed command ('\(term.status.headline)')",
              term.status.state == .failed && term.status.detail?.contains("TS2304") == true && term.status.headline.hasSuffix("failed in 3s"))
    }

    /// Poll a condition (UI updates arrive on the 1 Hz activity poller).
    static func waitFor(_ seconds: Double, _ cond: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !cond() && Date() < deadline { await step(0.2) }
    }
}

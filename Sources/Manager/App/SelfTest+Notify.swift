import AppKit
import ManagerKit

/// Self-test checks for notifications (recording sink; nothing is posted to macOS).
extension SelfTest {
    static func notifyChecks(_ tiles: TilesViewController, term: TermPane) async {
        guard let notifier = tiles.notifier, let sink = notifier.sink as? RecordingNoticeSink else {
            return check("test run records notices instead of posting", false)
        }
        check("test run records notices instead of posting", true)
        let original = notifier.isLooking
        defer { notifier.isLooking = original }
        func kinds() -> [Notice.Kind] { sink.delivered.filter { $0.paneID == term.paneID }.map(\.notice.kind) }

        // While the user looks at the terminal: silence.
        notifier.isLooking = { _ in true }
        let before = sink.delivered.count
        term.terminalView.send(txt: #"sh -c 'sleep 1; echo "error: watched failure"; sleep 2'"# + "\n")
        await waitFor(5) { term.status.state == .failed }
        check("no notice for the terminal you're looking at", sink.delivered.count == before)
        await waitFor(4) { term.foreground == nil }

        // Looking elsewhere: an error, then a prompt, each notify once.
        notifier.isLooking = { _ in false }
        term.terminalView.send(txt: #"sh -c 'sleep 1; echo "error: unseen failure"; sleep 2'"# + "\n")
        await waitFor(5) { kinds().contains(.failed) }
        check("error while away → notice", kinds().contains(.failed))
        await waitFor(4) { term.foreground == nil }
        term.terminalView.send(txt: #"sh -c 'printf "Deploy to prod? [y/N] "; read a'"# + "\n")
        await waitFor(5) { kinds().contains(.waiting) }
        check("prompt while away → notice", kinds().contains(.waiting))
        let title = sink.delivered.last { $0.notice.kind == .waiting }?.title ?? ""
        check("notice title names the folder ('\(title)')", title.hasSuffix((term.cwd as NSString?)?.lastPathComponent ?? "?"))
        term.terminalView.send(txt: "n\n")
        await waitFor(8) { term.foreground == nil && term.status.state != .waiting }

        // A long command finishing while away (the shell may still be redrawing; allow slack).
        term.terminalView.send(txt: "sleep 11\n")
        await waitFor(22) { kinds().contains(.finished) }
        check("long command finishing while away → notice", kinds().contains(.finished))
        check("a clean command isn't blamed for earlier errors on screen ('\(term.status.headline)')",
              term.status.state == .idle && term.status.headline.hasPrefix("sleep 11 finished"))
        check("each event notified once", kinds().filter { $0 == .failed }.count == 1 && kinds().filter { $0 == .waiting }.count == 1)
    }
}

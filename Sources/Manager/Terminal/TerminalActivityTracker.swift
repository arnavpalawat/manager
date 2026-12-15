import Darwin
import Foundation
import ManagerKit

/// The terminal's single foreground-process probe, and a record of when commands run
/// (for change attribution).
///
/// Event-driven, no timers of its own: `noteOutput` runs on SwiftTerm's parse thread after
/// every output batch (one `tcgetpgrp` syscall), `noteSubmit` on main when the user presses
/// Return, and `probe()` serves the pane's foreground-job detector. Every sample, whoever
/// takes it, updates the busy windows. State is guarded by `lock`, since threads differ.
final class TerminalActivityTracker: @unchecked Sendable {
    let paneID: PaneID
    static let maxWindows = 50

    private let lock = NSLock()
    private var shellPid: pid_t = 0
    private var ptyFD: Int32 = -1
    private var openSince: Date?
    private var windows: [ClosedRange<Date>] = []

    init(paneID: PaneID) { self.paneID = paneID }

    /// Begin probing a started shell.
    func attach(shellPid: pid_t, ptyFD: Int32) {
        lock.withLock { self.shellPid = shellPid; self.ptyFD = ptyFD }
    }

    /// Stop probing. Call before the PTY fd is closed, so a reused fd number is never probed.
    func detach() {
        lock.withLock {
            closeOpenWindow(at: Date())
            shellPid = 0
            ptyFD = -1
        }
    }

    /// A batch of output arrived: sample the foreground group and record transitions.
    func noteOutput() {
        lock.withLock { _ = probe(at: Date()) }
    }

    /// The user submitted a line. Silent fast commands (`sed -i`, `touch`) may never be seen
    /// busy on an output batch, so a submit counts as an instant of activity; the
    /// attributor's grace window then covers writes made just after it.
    func noteSubmit() {
        lock.withLock {
            let now = Date()
            _ = probe(at: now)
            if openSince == nil, shellPid > 0 { append(now...now) }
        }
    }

    /// Sample the foreground process group now (recording any busy transition).
    /// nil when it can't be read (not started, or detached).
    func probe() -> pid_t? {
        lock.withLock { probe(at: Date()) }
    }

    /// Current activity, probing now so a still-running command counts even without output.
    func snapshot() -> TerminalActivity {
        lock.withLock {
            let fg = probe(at: Date())
            var cwds: [String] = []
            if let c = Introspect.cwd(of: shellPid) { cwds.append(c) }
            if openSince != nil, let fg, let c = Introspect.cwd(of: fg), !cwds.contains(c) {
                cwds.append(c)
            }
            return TerminalActivity(paneID: paneID, busyWindows: windows, openBusySince: openSince, cwds: cwds)
        }
    }

    // MARK: Locked helpers

    private func probe(at now: Date) -> pid_t? {
        guard shellPid > 0, let fg = Introspect.foregroundGroup(ptyFD: ptyFD) else { return nil }
        let busy = fg != shellPid
        if busy, openSince == nil {
            openSince = now
        } else if !busy {
            closeOpenWindow(at: now)
        }
        return fg
    }

    private func closeOpenWindow(at now: Date) {
        guard let since = openSince else { return }
        openSince = nil
        append(since...max(since, now))
    }

    private func append(_ w: ClosedRange<Date>) {
        windows.append(w)
        if windows.count > Self.maxWindows { windows.removeFirst(windows.count - Self.maxWindows) }
    }
}

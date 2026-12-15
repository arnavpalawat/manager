import AppKit
import ManagerKit
import SwiftTerm

/// What to launch in a terminal pane.
struct TermSpec {
    var cwd: String
    /// Optional command typed into the shell once it starts (e.g. `npm run dev`).
    var startupCommand: String?
}

/// One terminal tile: a SwiftTerm view running the user's login shell in a PTY,
/// plus a status bar showing its working directory and git badge.
final class TermPane: NSView, TilePane, ActivityPolled, LocalProcessTerminalViewDelegate {
    let paneID: PaneID
    let terminalView: LocalProcessTerminalView
    let statusBar = TermStatusBar()
    let spec: TermSpec
    let activity = ActivityStamp()
    /// Foreground-command windows, for attributing repo changes to this terminal.
    let busy: TerminalActivityTracker
    private(set) var exitCode: Int32?
    private(set) var isRunning = false

    /// Live working directory of the shell (from the kernel, not shell integration).
    private(set) var cwd: String?
    /// Git repo containing `cwd`, if any.
    private(set) var repoRoot: String?

    /// Called on the main thread when the shell exits.
    var onExit: ((TermPane, Int32?) -> Void)?
    /// Called on main when this terminal moves into a different repo (or out of one).
    var onRepoChange: ((TermPane) -> Void)?
    /// Called on main when the shell's working directory changes.
    var onCwdChange: ((TermPane) -> Void)?

    /// Agent tree for a Claude session running in this terminal (created once the shell starts).
    private(set) var agents: AgentTreeAttachment?
    /// The agent-tree panel asked for this terminal to be focused (its orchestrator was clicked).
    var onRequestFocus: ((TermPane) -> Void)?
    /// Claude model dropdown and queued live switches (created once the shell starts).
    private(set) var model: ModelAttachment?

    /// The user's login shell.
    static var loginShell: String { ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh" }

    /// Write `chunks` to a PTY as separate writes, 0.15s apart, so Claude Code's paste
    /// detection doesn't swallow a trailing Enter as a newline inside the prompt.
    static func sendChunks(_ chunks: [String], send: @escaping (String) -> Void) {
        guard let first = chunks.first else { return }
        send(first)
        for (i, chunk) in chunks.dropFirst().enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15 * Double(i + 1)) { send(chunk) }
        }
    }

    /// Latest line-editor state from the zsh integration (nil: no integration, or a command is running).
    /// Never trusted on its own: editing re-checks it against the screen before acting.
    private(set) var promptReport: PromptReport?
    private var promptObservation: TerminalOscObservation?
    /// The input text and selection text ⌘A produced, so a following Delete/⌘X knows its exact extent.
    var inputSelectAll: (text: String, selectionText: String)?

    /// Where the mouse was last released (window coordinates), shared by all panes:
    /// it anchors a mouse selection to a place on screen. Set by the tiles' mouse monitor.
    static var lastMouseUp: (window: NSWindow?, point: NSPoint)?


    /// Lines of scrollback kept per terminal; bounds memory per pane.
    static var scrollbackLines = 5_000

    init(id: PaneID = PaneID(), spec: TermSpec) {
        self.paneID = id
        self.spec = spec
        let view = SubmitObservingTerminalView(frame: .zero)
        terminalView = view
        busy = TerminalActivityTracker(paneID: id)
        super.init(frame: .zero)
        view.onSubmit = { [busy] in busy.noteSubmit() }

        terminalView.processDelegate = self
        terminalView.changeScrollback(TermPane.scrollbackLines)
        // A blinking caret is a perpetual Core Animation that makes WindowServer composite
        // every frame while focused; a steady caret costs nothing at idle.
        terminalView.setCursorStyle(.steadyBlock)
        terminalView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        terminalView.nativeBackgroundColor = Theme.terminalBackground
        terminalView.nativeForegroundColor = Theme.terminalForeground
        terminalView.translatesAutoresizingMaskIntoConstraints = false
        statusBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(terminalView)
        addSubview(statusBar)
        NSLayoutConstraint.activate([
            terminalView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            terminalView.trailingAnchor.constraint(equalTo: trailingAnchor),
            terminalView.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            terminalView.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: TermStatusBar.height),
        ])
        wantsLayer = true
        layer?.backgroundColor = Theme.terminalBackground.cgColor

        // Runs on SwiftTerm's I/O thread per output batch: just a timestamp + an edge-triggered wake.
        let stamp = activity, tracker = busy
        terminalView.setProcessOutputHandler {
            stamp.touch()
            ActivityPoller.shared.noteActivity()
            tracker.noteOutput()
        }
        // Delivered on SwiftTerm's private queue; state is only touched on main.
        promptObservation = terminalView.observeOscEvents(codes: [PromptReport.oscCode]) { [weak self] event in
            guard let report = PromptReport.parse(event.payload) else { return }
            DispatchQueue.main.async { self?.promptReport = report == .ended ? nil : report }
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Spawn the login shell. Safe to call once.
    func start(environment: [String]) {
        guard !isRunning else { return }
        let shell = TermPane.loginShell
        let shellName = (shell as NSString).lastPathComponent
        // Leading "-" in argv[0] makes it a login shell, so PATH etc. come from the user's profile.
        terminalView.startProcess(
            executable: shell,
            args: [],
            environment: environment,
            execName: "-" + shellName,
            currentDirectory: spec.cwd
        )
        isRunning = true
        busy.attach(shellPid: terminalView.process.shellPid, ptyFD: terminalView.process.childfd)
        let attachment = AgentTreeAttachment(shellPid: terminalView.process.shellPid, host: self)
        attachment.onFocusOrchestrator = { [weak self] in self.map { $0.onRequestFocus?($0) } }
        attachment.sendToTerminal = { [weak self] text in self?.terminalView.send(txt: text) }
        agents = attachment
        let model = ModelAttachment(pane: self)
        model.sendToTerminal = { [weak self] text in self?.terminalView.send(txt: text) }
        statusBar.setAccessory(model.view)
        self.model = model
        ActivityPoller.shared.register(self)
        updateCwd(spec.cwd)
        if let cmd = spec.startupCommand, !cmd.isEmpty {
            terminalView.send(txt: cmd + "\n")
        }
    }

    /// End the shell like closing a terminal window does: SIGHUP, which interactive shells
    /// honour (and forward to their jobs). SwiftTerm's terminate() only sends SIGTERM, which
    /// zsh ignores, so before this the shell died only once the pane deallocated.
    func shutdown() {
        agents?.stop()
        model?.stop()
        ActivityPoller.shared.unregister(self)
        setRepo(nil)
        guard isRunning else { return }
        busy.detach() // before the PTY fd is closed
        let pid = shellPID
        terminalView.terminate()
        if pid > 0 { kill(pid, SIGHUP) }
        isRunning = false
    }

    func focusContent() { window?.makeFirstResponder(terminalView) }

    var shellPID: pid_t { terminalView.process?.shellPid ?? 0 }

    // MARK: ActivityPolled

    func poll() {
        guard isRunning else { return }
        if let dir = Introspect.cwd(of: shellPID) { updateCwd(dir) }
        let jobChanged = updateForeground()
        if jobChanged, aiSummary != nil, aiJob != foreground?.pgid { setAISummary(nil, forJob: nil) }
        // Summarize when output has settled, when the job changed, or every few seconds
        // during continuous output (a chatty dev server never settles).
        let now = CFAbsoluteTimeGetCurrent(), last = activity.last
        let settled = now - last > 0.4 && last > lastAnalyzedOutput
        if jobChanged || settled || (last > lastAnalyzedOutput && now - lastAnalysis > 5) {
            analyze()
            lastAnalyzedOutput = last
            lastAnalysis = now
        }
    }

    // MARK: Summary

    /// What this terminal is doing (rule-based, free, local).
    private(set) var status = TermStatus(state: .idle, headline: "idle")
    /// Called on main when the summary itself changes: (pane, previous status, duration of a
    /// job that just finished). Notifications use this; it never fires for git-badge updates.
    var onSummaryChange: ((TermPane, TermStatus, TimeInterval?) -> Void)?
    /// Called on main whenever `status` or the git badge changes (dashboard).
    var onStatusChange: ((TermPane) -> Void)?
    private var lastAnalyzedOutput: CFAbsoluteTime = 0
    private var lastAnalysis: CFAbsoluteTime = 0
    /// Job the current status (and its port) belongs to.
    private var statusJob: pid_t?

    /// Lines of the screen tail, with soft-wrapped rows rejoined, trailing blanks trimmed.
    /// - Parameter fromRow: only rows at or below this scroll-invariant row (a job's own output).
    ///   Ignored for full-screen apps, whose alternate screen has its own coordinates.
    func screenTail(maxLines: Int = 60, fromRow: Int? = nil) -> (lines: [String], fullScreen: Bool) {
        guard let snap = terminalView.terminalContentSnapshot(region: .history(maximumScrollbackRows: 40))
        else { return ([], false) }
        let first = snap.bufferKind == .alt ? Int.min : (fromRow ?? Int.min)
        var lines: [String] = []
        for row in snap.rows where row.absoluteRow <= snap.cursorRow && row.absoluteRow >= first {
            if row.isWrapped, !lines.isEmpty { lines[lines.count - 1] += row.text } else { lines.append(row.text) }
        }
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
        return (Array(lines.suffix(maxLines)), snap.bufferKind == .alt)
    }

    /// Cursor row (scroll-invariant) without copying any cells.
    private func cursorRow() -> Int? {
        terminalView.terminalContentSnapshot(region: .rows(0..<0))?.cursorRow
    }

    /// Where the shell's prompt was last seen: the next job's output starts on this row.
    private var promptRow: Int?
    /// First row of the current (or just finished) job's output.
    private var jobStartRow: Int?
    /// False when one job replaced another without the prompt being seen in between
    /// (typeahead), which makes `promptRow` stale.
    private var sawPromptSinceJob = false

    /// Row where the job's command line was typed: the last line at or above the cursor
    /// containing it. Nil when it can't be found (alias, function, scrolled away).
    private func startRow(ofCommand argv: [String]) -> Int? {
        let needle = ProcArgs.display(argv, maxLength: 400)
        guard !needle.isEmpty,
              let snap = terminalView.terminalContentSnapshot(region: .history(maximumScrollbackRows: 40))
        else { return nil }
        let floor = sawPromptSinceJob ? (promptRow ?? Int.min) : Int.min
        return snap.rows.reversed().first {
            $0.absoluteRow <= snap.cursorRow && $0.absoluteRow >= floor && $0.text.contains(needle)
        }?.absoluteRow
    }

    /// The lines the summary is judged on: the current/last job's own output.
    func summaryLines() -> [String] { jobTail().lines }

    private func jobTail() -> (lines: [String], fullScreen: Bool) {
        screenTail(fromRow: (foreground != nil || lastFinished != nil) ? jobStartRow : nil)
    }

    // MARK: AI summary (optional, Haiku)

    /// Excluded from AI summaries (per terminal).
    var aiMuted = false {
        didSet { if aiMuted { setAISummary(nil, forJob: nil) } }
    }
    /// One-line AI summary of the current job, if any.
    private(set) var aiSummary: String?
    private var aiJob: pid_t?

    /// Show an AI line for `job`; dropped if that job is no longer the one running.
    func setAISummary(_ text: String?, forJob job: pid_t?) {
        if text != nil, job != foreground?.pgid { return } // stale: a different job is running now
        aiSummary = text
        aiJob = job
        statusBar.setAI(text)
        onStatusChange?(self)
    }

    private func analyze() {
        // Judge a job only by its own output, not older commands still on screen.
        let tail = jobTail()
        // A finished job only frames the summary until the user does something else at the prompt.
        let finished = foreground == nil ? lastFinished.flatMap { f in
            activity.last - f.ended.timeIntervalSinceReferenceDate < 2 ? f : nil
        } : nil
        let ctx = TermContext(
            command: foreground?.command,
            lastCommand: finished?.command,
            lastDuration: finished?.duration,
            isFullScreen: tail.fullScreen,
            lines: tail.lines,
            previousPort: foreground != nil && foreground?.pgid == statusJob ? status.port : nil)
        let next = RuleEngine.evaluate(ctx)
        statusJob = foreground?.pgid
        guard next != status else { return }
        let previous = status
        status = next
        onSummaryChange?(self, previous, finished?.duration)
        statusBar.setSummary(next)
        onStatusChange?(self)
    }

    // MARK: Foreground job

    struct Job: Equatable {
        let pgid: pid_t
        let command: String
        let started: Date
        /// Full argv, for re-creating the command (templates).
        var argv: [String] = []
    }

    /// The job owning the terminal right now; nil = the shell prompt.
    private(set) var foreground: Job?
    /// The most recent job that returned control to the shell, with how long it ran.
    private(set) var lastFinished: (command: String, duration: TimeInterval, ended: Date)?

    /// Compare the PTY's foreground process group with the shell: different = a command is running.
    /// Returns true when the foreground job changed.
    @discardableResult
    private func updateForeground() -> Bool {
        // Shared probe: the same sample also updates the busy windows used for attribution.
        guard let pg = busy.probe() else { return false }
        if pg == shellPID {
            promptRow = cursorRow()
            sawPromptSinceJob = true
            guard let job = foreground else { return false }
            // The shell redraws its prompt the moment the job exits, so the last output
            // timestamp is a precise end time (the poll itself may be up to ~1s late).
            let lastOutput = Date(timeIntervalSinceReferenceDate: activity.last)
            let ended = lastOutput > job.started ? lastOutput : Date()
            lastFinished = (job.command, ended.timeIntervalSince(job.started), ended)
            foreground = nil
            return true
        }
        guard foreground?.pgid != pg else { return false }
        var argv = Introspect.argv(of: pg)
        if argv.isEmpty, let name = Introspect.name(of: pg) { argv = [name] }
        jobStartRow = startRow(ofCommand: argv)
            ?? (sawPromptSinceJob ? promptRow : nil)
            ?? cursorRow()
        sawPromptSinceJob = false
        foreground = Job(pgid: pg, command: ProcArgs.display(argv), started: Introspect.startTime(of: pg) ?? Date(),
                         argv: argv)
        return true
    }

    private func updateCwd(_ dir: String) {
        guard dir != cwd else { return }
        cwd = dir
        statusBar.cwdText = (dir as NSString).abbreviatingWithTildeInPath
        onCwdChange?(self)
        RepoResolver.shared.root(for: dir) { [weak self] root in
            guard let self, self.cwd == dir else { return } // a newer cd won
            self.setRepo(root)
        }
    }

    private func setRepo(_ root: String?) {
        guard root != repoRoot else { return }
        if let old = repoRoot { RepoMonitor.shared.unsubscribe(old, owner: self) }
        repoRoot = root
        statusBar.setGit(nil, inRepo: false)
        if let root {
            RepoMonitor.shared.subscribe(root, owner: self) { [weak self] status in
                guard let self else { return }
                self.statusBar.setGit(status, inRepo: true)
                self.onStatusChange?(self) // badge is part of what the dashboard shows
            }
        }
        onRepoChange?(self)
    }

    /// Renderer selection (see bench/BASELINE.md). `MANAGER_METAL=1|0` overrides, for measuring.
    static var useMetal: Bool = ProcessInfo.processInfo.environment["MANAGER_METAL"] == "1"

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // SwiftTerm requires a window before switching; failure leaves CoreGraphics in place.
        guard window != nil, Self.useMetal, !terminalView.isUsingMetalRenderer else { return }
        try? terminalView.setUseMetal(true)
    }

    // MARK: LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        isRunning = false
        busy.detach()
        promptReport = nil
        self.exitCode = exitCode
        ActivityPoller.shared.unregister(self)
        model?.stop()
        let code = exitCode.map(String.init) ?? "signal"
        terminalView.feed(text: "\r\n\u{1b}[2m[process exited: \(code)]\u{1b}[0m\r\n")
        onExit?(self, exitCode)
    }

    deinit {
        // Never leave orphaned shells or repo subscriptions behind.
        if let root = repoRoot { RepoMonitor.shared.unsubscribe(root, owner: self) }
        if isRunning { terminalView.terminate() }
    }
}

/// Reports pastes that contain a newline (they submit a command). Return keypresses are
/// observed by the tiles controller's key monitor: SwiftTerm's `keyDown` isn't overridable,
/// and its input path bypasses `send(source:data:)`.
private final class SubmitObservingTerminalView: LocalProcessTerminalView {
    var onSubmit: (() -> Void)?

    override func paste(_ sender: Any) {
        if NSPasteboard.general.string(forType: .string)?.contains(where: \.isNewline) == true { onSubmit?() }
        super.paste(sender)
    }
}

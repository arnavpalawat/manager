import AppKit
import ManagerKit
import SwiftTerm

/// Sheet that runs a vendor CLI's own login once for an account, in an embedded terminal, so the
/// user signs in exactly as they would at a shell while the login lands in the account's folder.
///
/// Claude's `setup-token` prints its token instead of storing it, so the sheet reads it back off
/// the terminal, hands it to `GatewayController.upsert(_:secret:)` and wipes the screen and its
/// own copy at once. Codex and Gemini write their own files; success is read from those.
///
/// A bare `LocalProcessTerminalView` is used rather than `TermPane`: a pane registers with the
/// model coordinator and the tile tree, and this child must never become a routable pane.
@MainActor
final class SignInSheetController: NSViewController, LocalProcessTerminalViewDelegate {
    /// `codex login` binds a fixed callback port, so a second login would fail mid-way.
    private static var codexLoginOpen = false
    /// Sheets started with `beginSheet` have no presenting controller to retain them.
    private static var hosted: [SignInSheetController] = []
    /// Bound on the terminal text kept in memory while looking for Claude's token.
    static let captureLimit = 64 << 10

    let account: Account
    /// True when the account ended up signed in. Called once, when the sheet goes away.
    var onFinish: ((Bool) -> Void)?

    let noteLabel = NSTextField(wrappingLabelWithString: "")
    let statusLabel = NSTextField(labelWithString: "")
    let doneButton = NSButton(title: "Done", target: nil, action: nil)
    let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    /// Shown in place of the terminal when there is nothing to run.
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let terminalView = LocalProcessTerminalView(frame: .zero)

    private var started = false
    private var running = false
    private var signedIn = false
    private var finished = false
    private var ownsCodexSlot = false
    /// Latest terminal text (bounded), Claude only. Never logged or shown; cleared on every exit.
    private var captured = ""
    private var capturedHasToken = false
    private let outputSignal = OutputSignal()

    init(account: Account) {
        self.account = account
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Present over `window`: as a sheet of its content controller when it has one, else as a
    /// plain sheet window.
    static func present(for account: Account, over window: NSWindow, onFinish: ((Bool) -> Void)? = nil) {
        let sheet = SignInSheetController(account: account)
        sheet.onFinish = onFinish
        if let host = window.contentViewController {
            host.presentAsSheet(sheet)
        } else {
            hosted.append(sheet)
            window.beginSheet(NSWindow(contentViewController: sheet))
        }
    }

    /// The terminal's environment: the app's own with the plan's changes applied (a nil value
    /// removes the variable), plus the emulator's TERM invariants, as `KEY=VALUE` lines.
    static func environment(for plan: VendorCLI.LoginPlan, base: [String: String]) -> [String] {
        EnvBuilder.build(base: base, global: [:], session: plan.environment)
    }

    // MARK: View

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 460))
        root.appearance = NSAppearance(named: .darkAqua)

        noteLabel.font = .systemFont(ofSize: 12)
        messageLabel.font = .systemFont(ofSize: 13)
        messageLabel.isHidden = true
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail

        terminalView.processDelegate = self
        terminalView.setCursorStyle(.steadyBlock)
        terminalView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        terminalView.nativeBackgroundColor = Theme.terminalBackground
        terminalView.nativeForegroundColor = Theme.terminalForeground

        // No Return/Escape key equivalents: the CLIs read both keys from the terminal (Gemini asks
        // for Enter), and a button claiming them would end the login instead.
        doneButton.target = self
        doneButton.action = #selector(done(_:))
        cancelButton.target = self
        cancelButton.action = #selector(cancel(_:))

        for v in [noteLabel, terminalView, messageLabel, statusLabel, doneButton, cancelButton] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            noteLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            noteLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            noteLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),

            terminalView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            terminalView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            terminalView.topAnchor.constraint(equalTo: noteLabel.bottomAnchor, constant: 10),
            terminalView.bottomAnchor.constraint(equalTo: doneButton.topAnchor, constant: -12),

            messageLabel.leadingAnchor.constraint(equalTo: terminalView.leadingAnchor),
            messageLabel.trailingAnchor.constraint(equalTo: terminalView.trailingAnchor),
            messageLabel.topAnchor.constraint(equalTo: terminalView.topAnchor, constant: 8),

            doneButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            doneButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            cancelButton.trailingAnchor.constraint(equalTo: doneButton.leadingAnchor, constant: -8),
            cancelButton.centerYAnchor.constraint(equalTo: doneButton.centerYAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: cancelButton.leadingAnchor, constant: -12),
            statusLabel.centerYAnchor.constraint(equalTo: doneButton.centerYAnchor),
        ])
        view = root
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard !started else { return }
        started = true
        start()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        teardown()
        finish(signedIn)
    }

    // MARK: Starting

    private func start() {
        let tool = VendorCLI.Tool(vendor: account.vendor)
        guard account.kind == .subscription else {
            return showMessage("This account uses an API key, so there is nothing to sign in to.")
        }
        guard let executable = VendorCLI.find(tool) else { return showMessage(Self.notInstalled(tool)) }
        if tool == .codex {
            guard !Self.codexLoginOpen else {
                return showMessage("Another Codex sign-in is already open. Finish or cancel it, then try again.")
            }
        }
        let paths = GatewayController.shared.paths
        do {
            if tool == .codex { try CodexCredentialSource.prepareHome(paths: paths, account: account) }
            try paths.prepare(account.id)
        } catch {
            return showMessage("Could not prepare this account's folder: \(error.localizedDescription)")
        }
        guard let plan = VendorCLI.loginPlan(for: account, paths: paths, executable: executable) else {
            return showMessage("This account's settings can't be used for a sign-in. Check its project id.")
        }
        noteLabel.stringValue = plan.note + "\n" + guidance()
        if tool == .codex {
            Self.codexLoginOpen = true
            ownsCodexSlot = true
        }
        if tool == .claude { watchOutput() }
        running = true
        statusLabel.stringValue = "Running " + (executable as NSString).lastPathComponent + "…"
        terminalView.startProcess(executable: plan.executable, args: plan.arguments,
                                  environment: Self.environment(for: plan, base: ProcessInfo.processInfo.environment),
                                  execName: nil, currentDirectory: NSHomeDirectory())
        view.window?.makeFirstResponder(terminalView)
    }

    /// One line about where this account's login ends up, under the CLI's own note.
    private func guidance() -> String {
        switch account.vendor {
        case .claude:
            return "The token is read from this terminal for “\(account.label)” "
                + "and cleared from the screen once saved."
        case .openai:
            return "The login is kept in “\(account.label)”'s own folder, apart from your usual Codex login."
        case .gemini:
            let project = account.projectID.flatMap { $0.isEmpty ? nil : " Project: \($0)." } ?? ""
            return "The login is kept in “\(account.label)”'s own folder, apart from your usual Gemini login."
                + project
        }
    }

    static func notInstalled(_ tool: VendorCLI.Tool) -> String {
        switch tool {
        case .claude:
            return "Claude Code was not found. Install it, then try again."
        case .codex:
            return "The Codex CLI was not found. Install the ChatGPT desktop app or the Codex CLI, then try again."
        case .gemini:
            return "The Gemini CLI is not installed. Install it with \"npm install -g @google/gemini-cli\" "
                + "and try again."
        }
    }

    private func showMessage(_ text: String) {
        terminalView.isHidden = true
        messageLabel.isHidden = false
        messageLabel.stringValue = text
        noteLabel.stringValue = "Signing in “\(account.label)” (\(account.vendor.displayName))."
        statusLabel.stringValue = ""
        doneButton.isEnabled = false
    }

    // MARK: Claude token capture

    /// SwiftTerm parses output on its I/O thread and offers no byte tap, so each output batch
    /// only raises a flag; the screen is then read back on main, at most a few times a second.
    private func watchOutput() {
        let signal = outputSignal
        terminalView.setProcessOutputHandler { [weak self] in
            guard signal.raise() else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                MainActor.assumeIsolated { self?.captureScreen() }
            }
        }
    }

    /// Keeps the latest screen and scrollback text, bounded. A redraw that no longer shows the
    /// token does not replace a copy that did, so a CLI that clears its output on exit still
    /// leaves the token to be found.
    private func captureScreen() {
        outputSignal.lower()
        guard !finished, !signedIn, account.vendor == .claude else { return }
        guard let snap = terminalView.terminalContentSnapshot(region: .history(maximumScrollbackRows: 1_000))
        else { return }
        var text = snap.rows.map(\.text).joined(separator: "\n")
        if text.utf8.count > Self.captureLimit {
            text = String(decoding: Array(text.utf8.suffix(Self.captureLimit)), as: UTF8.self)
        }
        let hasToken = SetupTokenCapture.token(in: text, columns: snap.dimensions.cols) != nil
        if hasToken || !capturedHasToken {
            captured = text
            capturedHasToken = hasToken
        }
    }

    /// Saves the token if one was printed; returns whether the account is now signed in.
    @discardableResult
    private func finishClaude() -> Bool {
        guard !signedIn else { return true }
        captureScreen()
        let columns = terminalView.terminalDimensions.cols
        guard let token = SetupTokenCapture.token(in: captured, columns: columns > 0 ? columns : nil) else {
            statusLabel.stringValue = "No token found in the output. Read the message above, then try again."
            return false
        }
        do {
            try GatewayController.shared.upsert(account, secret: token)
        } catch {
            clearCaptured()
            clearTerminal()
            statusLabel.stringValue = "Could not save the token: \(error)"
            return false
        }
        signedIn = true
        clearCaptured()
        clearTerminal()
        statusLabel.stringValue = "Signed in"
        return true
    }

    private func clearCaptured() {
        captured = ""
        capturedHasToken = false
    }

    /// A full reset (RIS) wipes the screen; scrollback is discarded separately.
    private func clearTerminal() {
        terminalView.feed(text: "\u{1b}c")
        terminalView.clearScrollback()
    }

    // MARK: Codex and Gemini

    @discardableResult
    private func checkLogin() -> Bool {
        let paths = GatewayController.shared.paths
        let identity: String?
        switch account.vendor {
        case .openai:
            guard CodexCredentialSource.isLoggedIn(paths: paths, account: account) else { return false }
            let info = CodexCredentialSource.planAndEmail(paths: paths, account: account)
            identity = info.email.map { email in info.plan.map { "\(email) (\($0))" } ?? email }
        case .gemini:
            guard GeminiCredentialSource.isLoggedIn(paths: paths, account: account) else { return false }
            identity = GeminiCredentialSource.email(paths: paths, account: account)
        case .claude:
            return false
        }
        if !signedIn { GatewayController.shared.clearHealth(account.id) }
        signedIn = true
        statusLabel.stringValue = identity.flatMap { $0.isEmpty ? nil : "Signed in as " + $0 } ?? "Signed in"
        return true
    }

    private func verify() -> Bool {
        account.vendor == .claude ? finishClaude() : checkLogin()
    }

    // MARK: Buttons

    @objc func done(_ sender: Any?) {
        guard verify() else {
            if account.vendor != .claude { statusLabel.stringValue = "Not signed in yet." }
            return
        }
        close()
    }

    @objc func cancel(_ sender: Any?) {
        teardown()
        finish(false)
        close()
    }

    private func close() {
        teardown()
        finish(signedIn)
        if presentingViewController != nil {
            dismiss(nil)
        } else if let window = view.window, let parent = window.sheetParent {
            parent.endSheet(window)
        }
        Self.hosted.removeAll { $0 === self }
    }

    private func finish(_ ok: Bool) {
        guard !finished else { return }
        finished = true
        onFinish?(ok)
    }

    /// Ends a still-running child and drops everything captured. Safe to call more than once.
    private func teardown() {
        terminalView.setProcessOutputHandler(nil)
        if running {
            let pid = terminalView.process?.shellPid ?? 0
            terminalView.terminate()
            if pid > 0 { kill(pid, SIGHUP) }
            running = false
        }
        releaseCodexSlot()
        clearCaptured()
        clearTerminal()
    }

    private func releaseCodexSlot() {
        guard ownsCodexSlot else { return }
        ownsCodexSlot = false
        Self.codexLoginOpen = false
    }

    // MARK: LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        guard running else { return }
        running = false
        releaseCodexSlot()
        let exit = exitCode.map { "Exited with status \($0)." } ?? "Ended by a signal."
        if verify() { return }
        // finishClaude already said why; Codex and Gemini only report that no login appeared.
        statusLabel.stringValue = exit + " " + (account.vendor == .claude ? statusLabel.stringValue : "Not signed in.")
    }

    func processFailedToStart(source: TerminalView, error: LocalProcessError) {
        running = false
        releaseCodexSlot()
        statusLabel.stringValue = "Could not start the sign-in: \(error)"
    }
}

/// Coalesces SwiftTerm's per-batch output notifications (I/O thread) into one main-thread read.
private final class OutputSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false

    /// True for the caller that should schedule the read.
    func raise() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if pending { return false }
        pending = true
        return true
    }

    func lower() {
        lock.lock()
        pending = false
        lock.unlock()
    }
}

import AppKit
import ManagerKit
import SwiftTerm

/// What to launch in a terminal pane.
struct TermSpec {
    var cwd: String
    /// Optional command typed into the shell once it starts (e.g. `npm run dev`).
    var startupCommand: String?
}

/// One terminal tile: a SwiftTerm view running the user's login shell in a PTY.
final class TermPane: NSView, TilePane, LocalProcessTerminalViewDelegate {
    let paneID: PaneID
    let terminalView: LocalProcessTerminalView
    let spec: TermSpec
    private(set) var exitCode: Int32?
    private(set) var isRunning = false

    /// Called on the main thread when the shell exits.
    var onExit: ((TermPane, Int32?) -> Void)?

    /// Agent tree for a Claude session running in this terminal (created once the shell starts).
    private(set) var agents: AgentTreeAttachment?
    /// The agent-tree panel asked for this terminal to be focused (its orchestrator was clicked).
    var onRequestFocus: ((TermPane) -> Void)?

    /// Lines of scrollback kept per terminal; bounds memory per pane.
    static var scrollbackLines = 5_000

    init(id: PaneID = PaneID(), spec: TermSpec) {
        self.paneID = id
        self.spec = spec
        terminalView = LocalProcessTerminalView(frame: .zero)
        super.init(frame: .zero)

        terminalView.processDelegate = self
        terminalView.changeScrollback(TermPane.scrollbackLines)
        terminalView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        terminalView.nativeBackgroundColor = Theme.terminalBackground
        terminalView.nativeForegroundColor = Theme.terminalForeground
        terminalView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(terminalView)
        NSLayoutConstraint.activate([
            terminalView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            terminalView.trailingAnchor.constraint(equalTo: trailingAnchor),
            terminalView.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            terminalView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        wantsLayer = true
        layer?.backgroundColor = Theme.terminalBackground.cgColor
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Spawn the login shell. Safe to call once.
    func start(environment: [String]) {
        guard !isRunning else { return }
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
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
        let attachment = AgentTreeAttachment(shellPid: terminalView.process.shellPid, host: self)
        attachment.onFocusOrchestrator = { [weak self] in self.map { $0.onRequestFocus?($0) } }
        attachment.sendToTerminal = { [weak self] text in self?.terminalView.send(txt: text) }
        agents = attachment
        if let cmd = spec.startupCommand, !cmd.isEmpty {
            terminalView.send(txt: cmd + "\n")
        }
    }

    /// Kill the shell (SIGHUP to the process group via SwiftTerm).
    func shutdown() {
        agents?.stop()
        guard isRunning else { return }
        terminalView.terminate()
        isRunning = false
    }

    func focusContent() { window?.makeFirstResponder(terminalView) }

    // MARK: LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        isRunning = false
        self.exitCode = exitCode
        let code = exitCode.map(String.init) ?? "signal"
        terminalView.feed(text: "\r\n\u{1b}[2m[process exited: \(code)]\u{1b}[0m\r\n")
        onExit?(self, exitCode)
    }

    deinit {
        // Never leave orphaned shells behind if a pane is dropped without terminate().
        if isRunning { terminalView.terminate() }
    }
}

import AppKit
import ManagerKit

/// Per-terminal agent-tree feature: owns the monitor and the tile's agents button.
/// The button exists only while the tile's Claude session has (or had) subagents.
final class AgentTreeAttachment: NSObject, NSPopoverDelegate {
    let button = AgentTreeButton()
    private(set) var snapshot: AgentTreeSnapshot?
    private let monitor: AgentTreeMonitor
    private let files: ClaudeFiles
    private let shellPid: Int32
    private var popover: NSPopover?
    private(set) weak var panel: AgentTreePanelController?

    /// The orchestrator was clicked in the panel: bring its terminal to focus.
    var onFocusOrchestrator: (() -> Void)?
    /// Writes to this terminal's PTY. Set by TermPane; the self-test replaces it to capture output.
    var sendToTerminal: ((String) -> Void)?

    enum SendResult: Equatable { case sent, notRunning, invalid }

    init(shellPid: Int32, host: NSView) {
        files = AgentTreeMonitor.filesForNewTerminals
        self.shellPid = shellPid
        monitor = AgentTreeMonitor(shellPid: shellPid, files: files)
        super.init()
        button.isHidden = true
        button.target = self
        button.action = #selector(open(_:))
        button.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(button) // added last, so it sits above the terminal view
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: host.topAnchor, constant: 6),
            button.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -18), // clear of the scroller
        ])
        monitor.onChange = { [weak self] snap in self?.apply(snap) }
        monitor.start()
    }

    deinit { monitor.stop() }

    func stop() {
        monitor.stop()
        popover?.close()
        onFocusOrchestrator = nil
        sendToTerminal = nil
    }

    /// Checked synchronously at send time, not from the last poll: if `claude` exited moments ago,
    /// typed text would reach the shell prompt and run as a command.
    func orchestratorIsLive() -> Bool {
        guard let s = snapshot, !s.orchestratorEnded,
              files.session(pid: s.session.pid)?.sessionId == s.session.sessionId else { return false }
        return ProcessTree.subtree(of: shellPid).contains(s.session.pid)
    }

    /// Type an agent control into the orchestrator's terminal.
    @discardableResult
    func perform(_ action: AgentControl.Action) -> SendResult {
        guard let keys = AgentControl.keystrokes(for: action), let send = sendToTerminal else { return .invalid }
        guard orchestratorIsLive() else { return .notRunning }
        send(keys[0])
        // Later chunks (Enter) go separately so Claude Code doesn't treat them as part of a paste.
        for (i, chunk) in keys.dropFirst().enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15 * Double(i + 1)) { [weak self] in
                self?.sendToTerminal?(chunk)
            }
        }
        return .sent
    }

    var isPanelOpen: Bool { popover?.isShown == true }

    /// Toggle the tree panel under the button.
    @objc func open(_ sender: Any?) {
        if let popover, popover.isShown { return popover.close() }
        guard let snapshot else { return }
        let vc = AgentTreePanelController(snapshot: snapshot)
        vc.perform = { [weak self] action in self?.perform(action) ?? .notRunning }
        vc.onFocusOrchestrator = { [weak self] in
            self?.popover?.close()
            self?.onFocusOrchestrator?()
        }
        let p = NSPopover()
        p.behavior = .transient
        p.contentViewController = vc
        p.delegate = self
        popover = p
        panel = vc
        p.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
    }

    func popoverDidClose(_ notification: Notification) {
        popover = nil
        panel = nil
    }

    private func apply(_ snap: AgentTreeSnapshot) {
        snapshot = snap
        button.update(graph: snap.graph, ended: snap.orchestratorEnded)
        panel?.update(snap)
    }
}

/// Small pill in the tile's top-right corner: "⑂ 3 running" / "⑂ 2 closed" / "⑂ ended".
final class AgentTreeButton: NSButton {
    init() {
        super.init(frame: .zero)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 4
        setButtonType(.momentaryChange)
        toolTip = "Show this session's agent tree"
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var intrinsicContentSize: NSSize {
        let s = super.intrinsicContentSize
        return NSSize(width: s.width + 14, height: s.height + 4)
    }

    func update(graph: AgentGraph, ended: Bool) {
        isHidden = graph.nodes.isEmpty
        let live = graph.liveCount
        let text: String
        if ended { text = "⑂ ended" }
        else if live > 0 { text = "⑂ \(live) running" }
        else { text = "⑂ \(graph.closedCount) closed" }
        attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ])
        layer?.backgroundColor = (live > 0 && !ended ? Theme.focusAccent : Theme.divider).cgColor
        invalidateIntrinsicContentSize()
    }
}

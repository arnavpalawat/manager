import AppKit
import ManagerKit

/// Per-terminal agent-tree feature: owns the monitor and the tile's agents button.
/// The button exists only while the tile's Claude session has (or had) subagents.
final class AgentTreeAttachment: NSObject, NSPopoverDelegate {
    let button = AgentTreeButton()
    private(set) var snapshot: AgentTreeSnapshot?
    private let monitor: AgentTreeMonitor
    private var popover: NSPopover?
    private(set) weak var panel: AgentTreePanelController?

    /// The orchestrator was clicked in the panel: bring its terminal to focus.
    var onFocusOrchestrator: (() -> Void)?

    init(shellPid: Int32, host: NSView) {
        monitor = AgentTreeMonitor(shellPid: shellPid, files: AgentTreeMonitor.filesForNewTerminals)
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
    }

    var isPanelOpen: Bool { popover?.isShown == true }

    /// Toggle the tree panel under the button.
    @objc func open(_ sender: Any?) {
        if let popover, popover.isShown { return popover.close() }
        guard let snapshot else { return }
        let vc = AgentTreePanelController(snapshot: snapshot)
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

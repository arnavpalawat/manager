import AppKit
import ManagerKit

/// Per-terminal agent-tree feature: owns the monitor and the tile's agents button.
/// The button exists only while the tile's Claude session has (or had) subagents.
final class AgentTreeAttachment {
    let button = AgentTreeButton()
    private(set) var snapshot: AgentTreeSnapshot?
    private let monitor: AgentTreeMonitor

    /// Called on the main thread after every change (the panel listens here).
    var onSnapshot: ((AgentTreeSnapshot) -> Void)?
    /// Button clicked.
    var onOpen: ((AgentTreeAttachment) -> Void)?

    init(shellPid: Int32, host: NSView) {
        monitor = AgentTreeMonitor(shellPid: shellPid, files: AgentTreeMonitor.filesForNewTerminals)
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
        onSnapshot = nil
        onOpen = nil
    }

    @objc private func open(_ sender: Any?) { onOpen?(self) }

    private func apply(_ snap: AgentTreeSnapshot) {
        snapshot = snap
        button.update(graph: snap.graph, ended: snap.orchestratorEnded)
        onSnapshot?(snap)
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

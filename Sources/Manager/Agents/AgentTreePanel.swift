import AppKit
import ManagerKit

/// Popover content: the session's agent tree, a "Show closed" toggle, and a detail pane for
/// the selected agent (lineage, end state, timing, report or transcript).
final class AgentTreePanelController: NSViewController {
    /// Clicking the orchestrator (node or breadcrumb) focuses the terminal it runs in.
    var onFocusOrchestrator: (() -> Void)?
    /// Sends a control to the orchestrator's terminal (after the user confirmed it here).
    var perform: ((AgentControl.Action) -> AgentTreeAttachment.SendResult)?

    private var snapshot: AgentTreeSnapshot
    private var includeClosed = false
    private var selected: String?
    private var showingTranscript = false
    private var loadToken = 0

    private let titleLabel = NSTextField(labelWithString: "")
    private let closedToggle = NSButton(checkboxWithTitle: "Show closed", target: nil, action: nil)
    private let canvas = AgentTreeCanvas()
    private let treeScroll = NSScrollView()
    private let crumbs = NSStackView()
    private let detail = NSTextView()
    private let detailScroll = NSScrollView()
    private let modeButton = NSButton(title: "Show transcript", target: nil, action: nil)

    // Controls: each action is staged in the confirm bar and only sent on "Send".
    private enum Pending { case interrupt, stop, message }
    private var pending: Pending?
    private let interruptButton = NSButton(title: "Interrupt orchestrator", target: nil, action: nil)
    private let stopButton = NSButton(title: "Stop agent", target: nil, action: nil)
    private let messageButton = NSButton(title: "Message agent…", target: nil, action: nil)
    private let confirmLabel = NSTextField(wrappingLabelWithString: "")
    private let messageField = NSTextField()
    private let sendButton = NSButton(title: "Send", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "")
    private var confirmBar: NSStackView!

    init(snapshot: AgentTreeSnapshot) {
        self.snapshot = snapshot
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        closedToggle.target = self
        closedToggle.action = #selector(toggleClosed(_:))

        canvas.onSelect = { [weak self] id in self?.select(id) }
        treeScroll.documentView = canvas
        treeScroll.hasVerticalScroller = true
        treeScroll.hasHorizontalScroller = true
        treeScroll.drawsBackground = false

        crumbs.orientation = .horizontal
        crumbs.spacing = 2

        detail.isEditable = false
        detail.isSelectable = true
        detail.drawsBackground = false
        detail.textContainerInset = NSSize(width: 4, height: 4)
        detail.isVerticallyResizable = true
        detail.autoresizingMask = [.width]
        detailScroll.documentView = detail
        detailScroll.hasVerticalScroller = true
        detailScroll.drawsBackground = false

        modeButton.target = self
        modeButton.action = #selector(toggleMode(_:))
        modeButton.controlSize = .small
        modeButton.isHidden = true

        let header = NSStackView(views: [titleLabel, NSView(), closedToggle])
        header.orientation = .horizontal
        let footer = NSStackView(views: [crumbs, NSView(), modeButton])
        footer.orientation = .horizontal
        let separator = NSBox()
        separator.boxType = .separator

        for (b, sel) in [(interruptButton, #selector(stageInterrupt(_:))), (stopButton, #selector(stageStop(_:))),
                         (messageButton, #selector(stageMessage(_:))), (sendButton, #selector(sendPending(_:))),
                         (cancelButton, #selector(cancelPending(_:)))] {
            b.target = self
            b.action = sel
            b.controlSize = .small
        }
        sendButton.keyEquivalent = "\r"
        messageField.placeholderString = "Message for the agent"
        messageField.controlSize = .small
        confirmLabel.font = .systemFont(ofSize: 11)
        confirmLabel.textColor = .secondaryLabelColor
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        let controls = NSStackView(views: [interruptButton, stopButton, messageButton, NSView(), statusLabel])
        controls.orientation = .horizontal
        let confirmButtons = NSStackView(views: [messageField, NSView(), cancelButton, sendButton])
        confirmButtons.orientation = .horizontal
        confirmBar = NSStackView(views: [confirmLabel, confirmButtons])
        confirmBar.orientation = .vertical
        confirmBar.alignment = .leading
        confirmBar.isHidden = true
        messageField.widthAnchor.constraint(greaterThanOrEqualToConstant: 360).isActive = true
        confirmButtons.widthAnchor.constraint(equalTo: confirmBar.widthAnchor).isActive = true
        confirmLabel.widthAnchor.constraint(equalTo: confirmBar.widthAnchor).isActive = true

        let root = NSStackView(views: [header, treeScroll, separator, footer, detailScroll, controls, confirmBar])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 8
        root.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        for v in [header, treeScroll, separator, footer, detailScroll, controls, confirmBar!] {
            v.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -20).isActive = true
        }
        treeScroll.heightAnchor.constraint(equalToConstant: 250).isActive = true
        detailScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
        view = root
        preferredContentSize = NSSize(width: 680, height: 620)
        render(animated: false)
        showDetail()
    }

    /// New data from the monitor while the panel is open.
    func update(_ snap: AgentTreeSnapshot) {
        let changedSelected = selected.map { snapshot.graph.nodes[$0] != snap.graph.nodes[$0] } ?? false
        snapshot = snap
        guard isViewLoaded else { return }
        render(animated: true)
        if changedSelected && !showingTranscript { showDetail() }
    }

    // MARK: Actions

    @objc private func toggleClosed(_ sender: NSButton) {
        includeClosed = sender.state == .on
        render(animated: true)
    }

    @objc private func toggleMode(_ sender: Any?) {
        showingTranscript.toggle()
        showDetail()
    }

    private func select(_ id: String) {
        if id == AgentGraph.rootID { onFocusOrchestrator?(); return }
        selected = id
        showingTranscript = false
        cancelPending(nil)
        render(animated: false)
        showDetail()
    }

    // MARK: Controls

    private var selectedLiveAgent: AgentNode? {
        guard !snapshot.orchestratorEnded, let id = selected, let n = snapshot.graph.nodes[id], n.isLive else { return nil }
        return n
    }

    private func updateControls() {
        interruptButton.isEnabled = !snapshot.orchestratorEnded
        stopButton.isEnabled = selectedLiveAgent != nil
        messageButton.isEnabled = selectedLiveAgent != nil
        // A staged stop/message whose agent has since ended (or orchestrator exited) is dropped.
        if let pending, pending != .interrupt ? selectedLiveAgent == nil : snapshot.orchestratorEnded {
            cancelPending(nil)
            statusLabel.stringValue = "No longer running — nothing sent."
        }
    }

    @objc private func stageInterrupt(_ sender: Any?) { stage(.interrupt) }
    @objc private func stageStop(_ sender: Any?) { stage(.stop) }
    @objc private func stageMessage(_ sender: Any?) { stage(.message) }

    private func stage(_ p: Pending) {
        pending = p
        statusLabel.stringValue = ""
        messageField.isHidden = p != .message
        messageField.stringValue = ""
        switch p {
        case .interrupt:
            confirmLabel.stringValue = AgentControl.preview(for: .interrupt) ?? ""
        case .stop:
            confirmLabel.stringValue = currentAction().flatMap { AgentControl.preview(for: $0) } ?? ""
        case .message:
            let who = selectedLiveAgent.map(Self.label) ?? "agent"
            confirmLabel.stringValue = "Type into the orchestrator a request to forward your message to \(who). The orchestrator decides how to deliver it."
        }
        confirmBar.isHidden = false
        if p == .message { view.window?.makeFirstResponder(messageField) }
    }

    private func currentAction() -> AgentControl.Action? {
        switch pending {
        case .interrupt?: return .interrupt
        case .stop?:
            guard let n = selectedLiveAgent else { return nil }
            return .stop(agentId: n.id, agentType: n.agentType, description: n.description)
        case .message?:
            guard let n = selectedLiveAgent else { return nil }
            return .message(agentId: n.id, agentType: n.agentType, text: messageField.stringValue)
        case nil: return nil
        }
    }

    @objc func sendPending(_ sender: Any?) {
        guard let action = currentAction() else { return cancelPending(nil) }
        switch perform?(action) ?? .notRunning {
        case .sent:
            statusLabel.stringValue = "Sent to the orchestrator."
            cancelPending(nil, keepStatus: true)
        case .notRunning:
            statusLabel.stringValue = "Orchestrator isn't running — nothing sent."
            cancelPending(nil, keepStatus: true)
        case .invalid:
            statusLabel.stringValue = pending == .message ? "Type a message first." : "Can't send that."
        }
    }

    @objc private func cancelPending(_ sender: Any?) { cancelPending(sender, keepStatus: false) }

    private func cancelPending(_ sender: Any?, keepStatus: Bool) {
        pending = nil
        confirmBar?.isHidden = true
        messageField.stringValue = ""
        if !keepStatus { statusLabel.stringValue = "" }
    }

    // MARK: Test hooks (self-test drives the confirm flow without synthesising clicks)

    func testStage(stop: Bool, message: String? = nil) {
        if let message { stage(.message); messageField.stringValue = message } else { stage(stop ? .stop : .interrupt) }
    }
    var testStatus: String { statusLabel.stringValue }
    var testConfirmVisible: Bool { !confirmBar.isHidden }

    // MARK: Rendering

    private func render(animated: Bool) {
        let s = snapshot.session
        let name = s.name ?? s.cwd.map { ($0 as NSString).lastPathComponent } ?? "Claude session"
        let g = snapshot.graph
        var state = "\(g.liveCount) running · \(g.closedCount) closed"
        if snapshot.orchestratorEnded { state = "ended · " + state }
        titleLabel.stringValue = "\(name) — \(state)"
        updateControls()
        canvas.render(view: g.view(includeClosed: includeClosed), graph: g,
                      rootSubtitle: snapshot.orchestratorEnded ? "exited" : (s.status ?? "running"),
                      selected: selected, animated: animated)
    }

    private func showDetail() {
        loadToken += 1
        crumbs.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let id = selected, let node = snapshot.graph.nodes[id] else {
            modeButton.isHidden = true
            setDetail(NSAttributedString(string: "Select an agent to see who spawned it, how it ended and what it reported.",
                                         attributes: Self.dim))
            return
        }

        // Lineage: Orchestrator › … › parent › self (each crumb selects that node).
        let chain = snapshot.graph.lineage(of: id).reversed()
        crumbs.addArrangedSubview(crumb("Orchestrator", id: AgentGraph.rootID))
        for n in chain {
            crumbs.addArrangedSubview(NSTextField(labelWithString: "›"))
            crumbs.addArrangedSubview(crumb(Self.label(n), id: n.id, current: n.id == id))
        }

        modeButton.isHidden = snapshot.subagentTranscripts[id] == nil
        modeButton.title = showingTranscript ? "Show report" : "Show transcript"

        let header = Self.header(for: node)
        setDetail(header)
        guard let url = snapshot.subagentTranscripts[id] else { return }
        let token = loadToken
        let transcript = showingTranscript
        let fallback = node.notificationResult
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let body: NSAttributedString
            if transcript {
                body = Self.transcriptText(TranscriptReader.tail(of: url))
            } else {
                let report = TranscriptReader.finalReport(of: url) ?? fallback
                body = NSAttributedString(string: report ?? (node.isLive ? "Still running — no report yet." : "No report found."),
                                          attributes: report == nil ? Self.dim : Self.body)
            }
            DispatchQueue.main.async {
                guard let self, self.loadToken == token else { return } // a newer selection won
                let all = NSMutableAttributedString(attributedString: header)
                all.append(NSAttributedString(string: transcript ? "\nTranscript (latest)\n" : "\nReport\n", attributes: Self.section))
                all.append(body)
                self.setDetail(all)
            }
        }
    }

    private func setDetail(_ s: NSAttributedString) {
        detail.textStorage?.setAttributedString(s)
        detail.scrollToBeginningOfDocument(nil)
    }

    private func crumb(_ title: String, id: String, current: Bool = false) -> NSButton {
        let b = CrumbButton(title: title, target: self, action: #selector(crumbClicked(_:)))
        b.targetID = id
        b.isBordered = false
        b.font = .systemFont(ofSize: 11, weight: current ? .bold : .regular)
        b.contentTintColor = current ? .labelColor : .linkColor
        return b
    }

    @objc private func crumbClicked(_ sender: CrumbButton) { select(sender.targetID) }

    // MARK: Formatting

    static func label(_ n: AgentNode) -> String { "\(n.agentType ?? "agent") \(n.id.prefix(6))" }

    private static let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor]
    private static let dim: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor]
    private static let section: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor]
    private static let titleAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor]

    private static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .medium
        return f
    }()

    static func duration(_ t: TimeInterval) -> String {
        let s = Int(t.rounded())
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \(s / 60 % 60)m"
    }

    static func statusText(_ n: AgentNode) -> String {
        switch n.end {
        case nil: return "running"
        case .completed?: return "completed"
        case .failed?: return "failed"
        case .stopped?: return "stopped"
        case .unknown?: return "ended (status unknown)"
        }
    }

    private static func header(for n: AgentNode) -> NSAttributedString {
        let out = NSMutableAttributedString(string: "\(n.agentType ?? "agent") — \(n.description ?? n.id)\n", attributes: titleAttrs)
        var facts = ["Status: \(statusText(n))"]
        if let s = n.startedAt { facts.append("started \(time.string(from: s))") }
        if let e = n.endedAt { facts.append("ended \(time.string(from: e))") }
        if let d = n.duration { facts.append(duration(d)) }
        else if n.isLive, let s = n.startedAt { facts.append("\(duration(Date().timeIntervalSince(s))) so far") }
        out.append(NSAttributedString(string: facts.joined(separator: " · ") + "\n", attributes: body))
        var meta = ["id \(n.id)", "depth \(n.depth)"]
        if let m = n.model { meta.append(m) }
        out.append(NSAttributedString(string: meta.joined(separator: " · ") + "\n", attributes: dim))
        if let summary = n.summary { out.append(NSAttributedString(string: summary + "\n", attributes: dim)) }
        return out
    }

    private static func transcriptText(_ entries: [TranscriptReader.Entry]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for e in entries {
            out.append(NSAttributedString(string: e.role == .assistant ? "agent  " : "input  ", attributes: section))
            out.append(NSAttributedString(string: String(e.text.prefix(2000)) + "\n\n", attributes: body))
        }
        if entries.isEmpty { out.append(NSAttributedString(string: "Transcript is empty.", attributes: dim)) }
        return out
    }
}

private final class CrumbButton: NSButton {
    var targetID = ""
}

/// Draws the tree: one view per node, edges drawn between them. Root on the left.
final class AgentTreeCanvas: NSView {
    var onSelect: ((String) -> Void)?

    private static let colW: CGFloat = 210, rowH: CGFloat = 56
    private static let nodeSize = NSSize(width: 190, height: 44)
    private static let margin: CGFloat = 10

    private var nodeViews: [String: AgentNodeView] = [:]
    private var edges: [(from: String, to: String, dashed: Bool)] = []

    override var isFlipped: Bool { true }

    func render(view: AgentGraph.View, graph: AgentGraph, rootSubtitle: String, selected: String?, animated: Bool) {
        let ids = Set(view.positions.keys)
        for (id, v) in nodeViews where !ids.contains(id) {
            v.removeFromSuperview()
            nodeViews[id] = nil
        }
        var maxX: CGFloat = 0, maxY: CGFloat = 0
        var moves: [(AgentNodeView, NSRect)] = []
        for (id, pos) in view.positions {
            let frame = NSRect(x: Self.margin + CGFloat(pos.depth) * Self.colW,
                               y: Self.margin + CGFloat(pos.row) * Self.rowH,
                               width: Self.nodeSize.width, height: Self.nodeSize.height)
            maxX = max(maxX, frame.maxX); maxY = max(maxY, frame.maxY)
            let v: AgentNodeView
            if let existing = nodeViews[id] {
                v = existing
                moves.append((v, frame))
            } else {
                v = AgentNodeView(id: id)
                v.onClick = { [weak self] id in self?.onSelect?(id) }
                v.frame = frame
                addSubview(v)
                nodeViews[id] = v
            }
            if id == AgentGraph.rootID {
                v.configure(glyph: "◆", glyphColor: Theme.focusAccent, title: "Orchestrator", subtitle: rootSubtitle,
                            ghost: false, selected: false)
            } else if let n = graph.nodes[id] {
                let (glyph, color) = Self.glyph(n)
                let note = view.entries[id]?.parentClosed == true ? "↑ parent closed · " : ""
                v.configure(glyph: glyph, glyphColor: color, title: AgentTreePanelController.label(n),
                            subtitle: note + (n.description ?? ""), ghost: !n.isLive, selected: id == selected)
            }
        }
        edges = view.entries.values.map { ($0.displayParent, $0.id, $0.parentClosed) }
        setFrameSize(NSSize(width: maxX + Self.margin, height: maxY + Self.margin))

        if animated, !moves.isEmpty {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.2
                for (v, f) in moves { v.animator().frame = f }
            }, completionHandler: { [weak self] in self?.needsDisplay = true })
        } else {
            for (v, f) in moves { v.frame = f }
        }
        needsDisplay = true
    }

    static func glyph(_ n: AgentNode) -> (String, NSColor) {
        switch n.end {
        case nil: return ("●", Theme.focusAccent)
        case .completed?: return ("✓", .systemGreen)
        case .failed?: return ("✕", .systemRed)
        case .stopped?: return ("■", .systemOrange)
        case .unknown?: return ("?", .secondaryLabelColor)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        for e in edges {
            guard let a = nodeViews[e.from]?.frame, let b = nodeViews[e.to]?.frame else { continue }
            let p0 = NSPoint(x: a.maxX, y: a.midY), p1 = NSPoint(x: b.minX, y: b.midY)
            let path = NSBezierPath()
            path.move(to: p0)
            let mid = (p0.x + p1.x) / 2
            path.curve(to: p1, controlPoint1: NSPoint(x: mid, y: p0.y), controlPoint2: NSPoint(x: mid, y: p1.y))
            path.lineWidth = 1.2
            if e.dashed { path.setLineDash([4, 3], count: 2, phase: 0) }
            let ghost = nodeViews[e.to]?.alphaValue ?? 1 < 1
            (ghost ? NSColor.tertiaryLabelColor : NSColor.secondaryLabelColor).setStroke()
            path.stroke()
        }
    }
}

final class AgentNodeView: NSView {
    let id: String
    var onClick: ((String) -> Void)?
    private let glyph = NSTextField(labelWithString: "")
    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")

    init(id: String) {
        self.id = id
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.backgroundColor = Theme.terminalBackground.cgColor
        for l in [glyph, title, subtitle] {
            l.translatesAutoresizingMaskIntoConstraints = false
            l.lineBreakMode = .byTruncatingTail
            addSubview(l)
        }
        glyph.font = .systemFont(ofSize: 12, weight: .bold)
        title.font = .systemFont(ofSize: 12, weight: .medium)
        subtitle.font = .systemFont(ofSize: 10)
        subtitle.textColor = .secondaryLabelColor
        NSLayoutConstraint.activate([
            glyph.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            glyph.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            title.leadingAnchor.constraint(equalTo: glyph.trailingAnchor, constant: 5),
            title.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            title.firstBaselineAnchor.constraint(equalTo: glyph.firstBaselineAnchor),
            subtitle.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            subtitle.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(glyph g: String, glyphColor: NSColor, title t: String, subtitle s: String, ghost: Bool, selected: Bool) {
        glyph.stringValue = g
        glyph.textColor = glyphColor
        title.stringValue = t
        subtitle.stringValue = s
        alphaValue = ghost ? 0.45 : 1
        layer?.borderWidth = selected ? 2 : 1
        layer?.borderColor = (selected ? Theme.focusAccent : Theme.divider).cgColor
        toolTip = s.isEmpty ? t : "\(t)\n\(s)"
    }

    override func mouseDown(with event: NSEvent) { onClick?(id) }
}

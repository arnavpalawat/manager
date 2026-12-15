import AppKit
import ManagerKit
import SwiftTerm

/// Per-terminal model feature: the status-bar dropdown, the pane's own choice, its launch
/// file, and a live switch queued until the running Claude session can safely take it.
///
/// A live switch is typed into Claude Code as `/model X`. It is only typed when the screen
/// shows the idle input box (never a dialog, where Enter would confirm an option), the user
/// hasn't typed for a moment, and Claude isn't mid-turn. A draft is stashed with Ctrl+S
/// first and Claude Code restores it. Otherwise the switch stays queued and is retried.
@MainActor
final class ModelAttachment: NSObject {
    let paneID: PaneID
    let popup = NSPopUpButton(frame: .zero, pullsDown: false)
    let queuedLabel = NSTextField(labelWithString: "switch queued")
    /// Holds the label and popup; the status bar places it.
    let view: NSStackView

    /// nil = follow the global (toolbar) choice.
    private(set) var override: ModelChoice?
    /// A live switch waiting for a safe moment.
    private(set) var pending: ModelChoice?
    var lastUserInput: CFAbsoluteTime = 0

    /// Writes to this terminal's PTY. Set by TermPane; the self-test may replace it.
    var sendToTerminal: ((String) -> Void)?

    private weak var pane: TermPane?
    private let coordinator = ModelCoordinator.shared
    static let globalTag = -1
    static let claudeProcessName = "claude"

    init(pane: TermPane) {
        self.pane = pane
        paneID = pane.paneID
        view = NSStackView(views: [queuedLabel, popup])
        super.init()

        let font = NSFont.systemFont(ofSize: 10.5)
        popup.controlSize = .mini
        popup.font = font
        popup.isBordered = false
        popup.target = self
        popup.action = #selector(choose(_:))
        popup.toolTip = "Claude model for this terminal. `claude` started here uses it; "
            + "a running session switches when its prompt is idle."
        queuedLabel.font = font
        queuedLabel.textColor = Theme.gitModified
        queuedLabel.isHidden = true
        queuedLabel.toolTip = "Claude is busy or showing a dialog; the switch is typed once its prompt is idle."
        view.orientation = .horizontal
        view.spacing = 6
        buildMenu()
        coordinator.register(self)
    }

    func stop() {
        pending = nil
        sendToTerminal = nil
        coordinator.unregister(paneID)
        refreshUI()
    }

    var effective: ModelChoice { ModelChoice.effective(override: override, global: coordinator.global) }

    func ownsResponder(_ r: NSResponder) -> Bool { r === pane?.terminalView }

    // MARK: Menu

    private func buildMenu() {
        let menu = NSMenu()
        let global = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        global.tag = Self.globalTag
        menu.addItem(global)
        menu.addItem(.separator())
        for (i, c) in ModelChoice.catalog.enumerated() {
            let item = NSMenuItem(title: c.displayName, action: nil, keyEquivalent: "")
            item.tag = i
            menu.addItem(item)
        }
        popup.menu = menu
        refreshUI()
    }

    @objc private func choose(_ sender: Any?) {
        guard let tag = popup.selectedItem?.tag else { return }
        let choice: ModelChoice? = tag == Self.globalTag ? nil : ModelChoice.catalog[tag]
        setOverride(choice)
        // The popup took the click; hand the keyboard back to the terminal.
        pane?.focusContent()
    }

    /// Set this terminal's own choice (nil = follow global).
    func setOverride(_ choice: ModelChoice?) {
        let before = effective
        override = choice
        refreshUI()
        if effective != before { effectiveDidChange() }
    }

    func globalDidChange() {
        refreshUI()
        if override == nil { effectiveDidChange() }
    }

    private func effectiveDidChange() {
        coordinator.writeLaunchFile(effective, for: paneID)
        queueLiveSwitch(effective)
    }

    private func refreshUI() {
        popup.menu?.item(withTag: Self.globalTag)?.title = "Global · " + coordinator.global.displayName
        let tag = override.flatMap { o in ModelChoice.catalog.firstIndex(of: o) } ?? Self.globalTag
        popup.selectItem(withTag: tag)
        queuedLabel.isHidden = pending == nil
    }

    // MARK: Live switching

    enum ClaudeState: Equatable { case foreground, background, absent }

    /// Where `claude` is in this terminal, checked now (not from a cached poll).
    func claudeState() -> ClaudeState {
        guard let pane, pane.isRunning else { return .absent }
        let fd = pane.terminalView.process.childfd
        if let group = Introspect.foregroundGroup(ptyFD: fd),
           Introspect.name(of: group) == Self.claudeProcessName {
            return .foreground
        }
        let inShell = ProcessTree.subtree(of: pane.shellPID).dropFirst()
            .contains { Introspect.name(of: $0) == Self.claudeProcessName }
        return inShell ? .background : .absent
    }

    private func queueLiveSwitch(_ choice: ModelChoice) {
        // No session running: the launch file already covers the next `claude`.
        guard claudeState() != .absent else { return setPending(nil) }
        setPending(choice)
        tryPendingSwitch()
        if pending != nil { coordinator.schedulePendingChecks() }
    }

    private func setPending(_ c: ModelChoice?) {
        pending = c
        refreshUI()
    }

    /// Type the queued switch if, right now, it is safe to.
    func tryPendingSwitch() {
        guard let choice = pending, let pane else { return }
        switch claudeState() {
        case .absent: return setPending(nil)      // session ended; the launch file covers the next one
        case .background: return                   // e.g. suspended with ^Z: wait for it to return
        case .foreground: break
        }
        let state = ClaudePrompt.classify(rows: Self.screenRows(of: pane.terminalView))
        let quiet = CFAbsoluteTimeGetCurrent() - lastUserInput
        switch ModelSwitchPlan.step(for: choice, state: state, secondsSinceUserInput: quiet) {
        case .wait:
            return
        case .drop:
            setPending(nil)
        case .send(let chunks):
            setPending(nil)
            TermPane.sendChunks(chunks) { [weak self] in self?.sendToTerminal?($0) }
        }
    }

    /// The live screen as classifier cells (thread-safe SwiftTerm snapshot).
    static func screenRows(of view: TerminalView) -> [[ClaudePrompt.Cell]] {
        guard let snap = view.terminalContentSnapshot(region: .history(maximumScrollbackRows: -1), buffer: .active)
        else { return [] }
        return snap.rows.map { row in
            row.cells.map { cell in
                ClaudePrompt.Cell(text: cell.isBlank ? " " : cell.text, dim: cell.attribute.style.contains(.dim))
            }
        }
    }
}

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
    private(set) var override: ModelSelection?
    /// A live switch of the main model, waiting for a safe moment.
    private(set) var pending: ModelChoice?
    var lastUserInput: CFAbsoluteTime = 0
    /// The config last written to this terminal's launch file.
    private(set) var applied: LaunchConfig

    /// Writes to this terminal's PTY. Set by TermPane; the self-test may replace it.
    var sendToTerminal: ((String) -> Void)?

    private weak var pane: TermPane?
    private let coordinator = ModelCoordinator.shared
    static let claudeProcessName = "claude"

    init(pane: TermPane) {
        self.pane = pane
        paneID = pane.paneID
        view = NSStackView(views: [queuedLabel, popup])
        // The terminal was spawned with the global config (see ModelCoordinator.sessionEnvironment).
        applied = coordinator.launchConfig(for: coordinator.global)
        super.init()

        let font = NSFont.systemFont(ofSize: 10.5)
        popup.controlSize = .mini
        popup.font = font
        popup.isBordered = false
        popup.target = self
        popup.action = #selector(choose(_:))
        queuedLabel.font = font
        queuedLabel.textColor = Theme.gitModified
        queuedLabel.isHidden = true
        queuedLabel.toolTip = "Claude is busy or showing a dialog; the switch is typed once its prompt is idle."
        view.orientation = .horizontal
        view.spacing = 6
        rebuildMenu()
        coordinator.register(self)
    }

    func stop() {
        pending = nil
        sendToTerminal = nil
        coordinator.unregister(paneID)
        refreshUI()
    }

    /// The selection in force for this terminal.
    var selection: ModelSelection { coordinator.profiles.validated(override ?? coordinator.global) }

    func ownsResponder(_ r: NSResponder) -> Bool { r === pane?.terminalView }

    // MARK: Menu

    private func rebuildMenu() {
        let g = "Global · " + coordinator.profiles.displayName(coordinator.global)
        popup.menu = ModelMenu.build(profiles: coordinator.profiles, globalTitle: g)
        refreshUI()
    }

    @objc private func choose(_ sender: Any?) {
        guard let item = popup.selectedItem else { return }
        defer { pane?.focusContent() } // the popup took the click; hand the keyboard back
        switch item.tag {
        case ModelMenu.editTag:
            refreshUI() // put the selection back
            coordinator.onEditProfiles?()
        case ModelMenu.globalTag:
            setOverride(nil)
        default:
            if let s = ModelMenu.selection(of: item) { setOverride(s) }
        }
    }

    /// Set this terminal's own choice (nil = follow global).
    func setOverride(_ s: ModelSelection?) {
        override = s.map(coordinator.profiles.validated)
        refreshUI()
        apply()
    }

    /// The global choice or the profile list changed.
    func selectionsDidChange() {
        if let o = override { override = coordinator.profiles.validated(o) }
        rebuildMenu()
        apply()
    }

    /// Write the launch file if the resolved config changed; switch a live session's main
    /// model only if that part changed (subagent/fallback can only apply at the next launch).
    private func apply() {
        let config = coordinator.launchConfig(for: selection)
        guard config != applied else { return }
        let mainChanged = config.orchestrator != applied.orchestrator
        applied = config
        coordinator.writeLaunchFile(config, for: paneID)
        if mainChanged { queueLiveSwitch(config.orchestrator) }
        refreshUI()
    }

    private func refreshUI() {
        coordinator.writeStatus(for: self)
        ModelMenu.select(override, in: popup)
        queuedLabel.isHidden = pending == nil
        let summary: String
        if case .profile(let id) = selection, let p = coordinator.profiles.profile(id) {
            summary = ModelMenu.summary(p)
        } else {
            summary = "Main: " + coordinator.profiles.displayName(selection)
        }
        popup.toolTip = summary + "\nNew `claude` sessions here start with this. A running session "
            + "switches its main model when its prompt is idle; subagent and fallback changes apply on next launch."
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

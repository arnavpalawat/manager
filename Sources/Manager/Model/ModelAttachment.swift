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
///
/// Prompt caches are per model, so a live switch makes the next request re-read the whole
/// context. When the pane's last status snapshot says that is >= 50k tokens on a warm cache,
/// the switch is not typed: the pane shows "Switch now (re-reads ~Nk tokens)" / "On next launch"
/// in its status bar and waits for the user. With a global change each affected pane asks on
/// its own, with its own number. No snapshot yet means no ask (typed as before).
@MainActor
final class ModelAttachment: NSObject {
    let paneID: PaneID
    let popup = NSPopUpButton(frame: .zero, pullsDown: false)
    let queuedLabel = NSTextField(labelWithString: "switch queued")
    /// This terminal's account route (its own, or the app default).
    let routePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    /// Holds the label and popups; the status bar places it.
    let view: NSStackView

    /// nil = follow the global (toolbar) choice.
    private(set) var override: ModelSelection?
    /// A live switch of the main model, waiting for a safe moment.
    private(set) var pending: ModelChoice?
    var lastUserInput: CFAbsoluteTime = 0
    /// The config last written to this terminal's launch file.
    private(set) var applied: LaunchConfig
    /// The main model the running session is believed to be on: what was last typed into it, or
    /// the launch file's model when no session runs. A change back to it types nothing.
    private(set) var live: ModelChoice
    /// The claude process group `live` was last confirmed for; a different one means a restart.
    private var liveSession: pid_t?
    /// A costly switch waiting for the user's answer, with its marginal token cost.
    private(set) var asking: (target: ModelChoice, cost: ModelSwitchCost)?
    let askLabel = NSTextField(labelWithString: "")
    let switchNowButton = NSButton(title: "", target: nil, action: nil)
    let nextLaunchButton = NSButton(title: "On next launch", target: nil, action: nil)

    /// Writes to this terminal's PTY. Set by TermPane; the self-test may replace it.
    var sendToTerminal: ((String) -> Void)?

    private weak var pane: TermPane?
    private let coordinator = ModelCoordinator.shared
    static let claudeProcessName = "claude"
    /// What the route menu was last built from. The gateway's change notification also fires
    /// for usage and cooldowns; the menu is rebuilt only when something it shows moved.
    private var routeShown: RouteMenuState?
    private var gatewayObserver: NSObjectProtocol?

    private struct RouteMenuState: Equatable {
        var routing: RoutingConfig
        var override: RouteSelection?
        var served: Bool
    }

    init(pane: TermPane) {
        self.pane = pane
        paneID = pane.paneID
        view = NSStackView(views: [askLabel, switchNowButton, nextLaunchButton, queuedLabel, routePopup, popup])
        // The terminal was spawned with the global config (see ModelCoordinator.sessionEnvironment).
        applied = coordinator.launchConfig(for: coordinator.global, pane: pane.paneID)
        live = applied.orchestrator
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
        askLabel.font = font
        askLabel.textColor = Theme.gitModified
        askLabel.stringValue = "Switching model:"
        for b in [switchNowButton, nextLaunchButton] {
            b.controlSize = .mini
            b.font = font
            b.bezelStyle = .inline
            b.target = self
            b.isHidden = true
        }
        askLabel.isHidden = true
        switchNowButton.action = #selector(switchNow)
        nextLaunchButton.action = #selector(onNextLaunch)
        routePopup.controlSize = .mini
        routePopup.font = font
        routePopup.isBordered = false
        routePopup.target = self
        routePopup.action = #selector(chooseRoute(_:))
        routePopup.toolTip = "Accounts that serve claude in this terminal. Changing between routes applies to "
            + "the running session's next request; switching between Direct and a route applies the next time "
            + "claude starts here."
        view.orientation = .horizontal
        view.spacing = 6
        rebuildMenu()
        syncRouteMenu()
        // Launch file and status line already follow the gateway through ModelCoordinator;
        // this only keeps the dropdown current.
        gatewayObserver = NotificationCenter.default.addObserver(
            forName: GatewayController.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncRouteMenu() }
        }
        coordinator.register(self)
    }

    func stop() {
        if let gatewayObserver { NotificationCenter.default.removeObserver(gatewayObserver) }
        gatewayObserver = nil
        pending = nil
        asking = nil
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

    /// Rebuild the route menu if the routes, the default, this pane's route or whether the
    /// gateway is serving it changed, and show this pane's route.
    private func syncRouteMenu() {
        let gateway = GatewayController.shared
        let state = RouteMenuState(routing: gateway.routing, override: gateway.override(for: paneID),
                                   served: RouteMenu.isServed(paneID))
        guard state != routeShown else { return }
        routeShown = state
        let d = "Default · " + state.routing.displayName(state.routing.defaultSelection)
        routePopup.menu = RouteMenu.build(routing: state.routing, defaultTitle: d, servingPane: paneID)
        RouteMenu.select(state.override, in: routePopup)
    }

    @objc private func chooseRoute(_ sender: Any?) {
        guard let item = routePopup.selectedItem else { return }
        defer { pane?.focusContent() } // the popup took the click; hand the keyboard back
        let gateway = GatewayController.shared
        switch item.tag {
        case RouteMenu.defaultTag:
            gateway.setOverride(nil, for: paneID)
        case RouteMenu.skipTag:
            RouteMenu.select(gateway.override(for: paneID), in: routePopup)
            gateway.skipServingAccount(for: paneID)
        case RouteMenu.editTag:
            RouteMenu.select(gateway.override(for: paneID), in: routePopup)
            gateway.onEditRoutes?()
        case RouteMenu.accountsTag:
            RouteMenu.select(gateway.override(for: paneID), in: routePopup)
            gateway.onShowAccounts?()
        default:
            if let s = RouteMenu.selection(of: item) { gateway.setOverride(s, for: paneID) }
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
        let config = coordinator.launchConfig(for: selection, pane: paneID)
        guard config != applied else { return }
        syncLiveToSession() // before `applied` moves: it is what a restarted session launched with
        applied = config
        coordinator.writeLaunchFile(config, for: paneID)
        routeMainModel()
        refreshUI()
    }

    /// Decide what the (possibly new) main model means for a running session. Subagent/fallback
    /// changes leave it equal to `live` and so type nothing.
    private func routeMainModel() {
        let target = applied.orchestrator
        // No session running: the launch file already covers the next `claude`.
        guard claudeState() != .absent else { return sessionGone() }
        let snap = coordinator.usage?.paneCache[paneID]
        let decision = ModelSwitchPlan.decide(live: live, target: target, contextTokens: snap?.contextTokens,
                                              warmth: CacheWarmth(snap?.cache, now: Date()))
        switch decision {
        case .none:
            setPending(nil); setAsking(nil)
        case .type:
            setAsking(nil); queueLiveSwitch(target)
        case .ask(let cost):
            setPending(nil); setAsking((target, cost))
        }
    }

    /// The session ended (or none runs): the launch file is what the next one reads.
    private func sessionGone() {
        live = applied.orchestrator
        liveSession = nil
        setPending(nil)
        setAsking(nil)
    }

    /// If the foreground claude is a different process than the one `live` was tracked for (it
    /// restarted, e.g. after "On next launch"), it started from the launch file: `live` becomes
    /// `applied`'s model. Returns true when a restart was detected.
    @discardableResult
    private func syncLiveToSession() -> Bool {
        guard claudeState() == .foreground, let pid = pane?.busy.probe() else { return false }
        let r = ModelSwitchPlan.reconcileLive(live: live, recorded: liveSession, current: pid,
                                              launchModel: applied.orchestrator)
        live = r.live
        liveSession = pid
        return r.changed
    }

    private func setAsking(_ a: (target: ModelChoice, cost: ModelSwitchCost)?) {
        asking = a
        refreshUI()
    }

    @objc private func switchNow() {
        guard let a = asking else { return }
        defer { pane?.focusContent() }
        setAsking(nil)
        // A restarted session already launched on the file's model, and the ask's cost was
        // measured on the old one: nothing to switch.
        if syncLiveToSession() { return }
        // Typed only once the prompt classifies as ready, like any live switch.
        guard claudeState() != .absent else { return sessionGone() }
        queueLiveSwitch(a.target)
    }

    /// Keep the launch file's choice (already written) and leave the running session alone.
    @objc private func onNextLaunch() {
        defer { pane?.focusContent() }
        setAsking(nil)
    }

    private func refreshUI() {
        coordinator.writeStatus(for: self)
        ModelMenu.select(override, in: popup)
        queuedLabel.isHidden = pending == nil
        askLabel.isHidden = asking == nil
        switchNowButton.isHidden = asking == nil
        nextLaunchButton.isHidden = asking == nil
        if let a = asking {
            askLabel.stringValue = "Switch to \(a.target.displayName)?"
            switchNowButton.title = "Switch now (\(a.cost.message ?? "re-reads context"))"
        }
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
        if let group = pane.busy.probe(),
           Introspect.name(of: group) == Self.claudeProcessName {
            return .foreground
        }
        let inShell = ProcessTree.subtree(of: pane.shellPID).dropFirst()
            .contains { Introspect.name(of: $0) == Self.claudeProcessName }
        return inShell ? .background : .absent
    }

    private func queueLiveSwitch(_ choice: ModelChoice) {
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
        case .absent: return sessionGone()         // session ended; the launch file covers the next one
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
            live = choice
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

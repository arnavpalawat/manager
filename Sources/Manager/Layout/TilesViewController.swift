import AppKit
import ManagerKit

/// Right-hand tiling area: owns the layout tree, the pane objects and focus.
final class TilesViewController: NSViewController {
    private let container = TileContainerView()
    private(set) var tree: LayoutNode?
    private(set) var panes: [PaneID: TilePane] = [:]
    private(set) var focused: PaneID?
    private var clickMonitor: Any?
    private var keyMonitor: Any?
    /// Attributes session-repo changes to terminals; shared by every Changes tile.
    let vcs = VCSTracker()

    /// User-defined env applied to every terminal (wired to the config store later).
    var globalEnv: [String: String] = [:]
    /// Folder chosen for the session; new terminals start here.
    var sessionRoot: String = NSHomeDirectory() {
        didSet {
            if sessionRoot != oldValue, vcs.state != .idle { vcs.start(sessionRoot: sessionRoot) }
            guard sessionRoot != oldValue, gitPane != nil else { return }
            let root = sessionRoot
            RepoResolver.shared.root(for: root) { [weak self] repo in
                guard let self, self.sessionRoot == root else { return }
                self.sessionRepoRoot = repo
                self.updateGitFollow()
            }
        }
    }

    override func loadView() {
        container.onRatioChange = { [weak self] path, ratio in
            guard let self, let tree = self.tree else { return }
            self.tree = tree.settingRatio(ratio, at: path)
            self.container.tree = self.tree
        }
        view = container
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if tree == nil { openFirstTerminal() }
        if vcs.state == .idle {
            vcs.activityProvider = { [weak self] in self?.terminalActivity() ?? [] }
            vcs.start(sessionRoot: sessionRoot)
        }
        installClickMonitor()
        installSubmitMonitor()
    }

    deinit {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    // MARK: Pane creation

    private func makeTerminal(cwd: String, command: String? = nil) -> TermPane {
        let pane = TermPane(spec: TermSpec(cwd: cwd, startupCommand: command))
        pane.onExit = { [weak self] pane, code in
            // Clean exits (e.g. typing `exit`) close the tile; failures stay visible.
            if code == 0 { self?.close(pane.paneID) }
        }
        pane.onRequestFocus = { [weak self] pane in self?.focus(pane.paneID) }
        pane.onRepoChange = { [weak self] pane in
            if pane.paneID == self?.focused { self?.updateGitFollow() }
            self?.refreshDashboard()
        }
        pane.onStatusChange = { [weak self] _ in self?.refreshDashboard() }
        return pane
    }

    private func start(_ pane: TilePane) {
        guard let term = pane as? TermPane else { return }
        let base = ProcessInfo.processInfo.environment
        // Shell integration so `claude` launched here uses this terminal's model.
        let session = ModelCoordinator.shared.sessionEnvironment(
            for: term.paneID, shell: TermPane.loginShell, base: base, globalEnv: globalEnv)
        term.start(environment: EnvBuilder.build(
            base: base, global: globalEnv, session: session,
            appendPath: Bundle.main.executableURL?.deletingLastPathComponent().path))
    }

    private func openFirstTerminal() {
        let pane = makeTerminal(cwd: sessionRoot)
        panes[pane.paneID] = pane
        tree = .leaf(pane.paneID)
        focused = pane.paneID
        apply()
        start(pane)
        pane.focusContent()
    }

    // MARK: Commands (menu / hotkeys)

    @objc func splitRight(_ sender: Any?) { split(.horizontal) }
    @objc func splitDown(_ sender: Any?) { split(.vertical) }

    @objc func closePane(_ sender: Any?) {
        if let focused { close(focused) }
    }

    /// Menu item tags encode the direction: 0 left, 1 right, 2 up, 3 down.
    static func direction(tag: Int) -> Direction {
        [Direction.left, .right, .up, .down][max(0, min(3, tag))]
    }

    @objc func focusNeighborAction(_ sender: Any?) {
        guard let tag = (sender as? NSMenuItem)?.tag else { return }
        focusNeighbor(Self.direction(tag: tag))
    }

    @objc func swapWithNeighborAction(_ sender: Any?) {
        guard let tag = (sender as? NSMenuItem)?.tag else { return }
        swapWithNeighbor(Self.direction(tag: tag))
    }

    /// ⌘1–9: tag is the 1-based pane number in reading order.
    @objc func focusPaneNumber(_ sender: Any?) {
        guard let n = (sender as? NSMenuItem)?.tag else { return }
        focusPane(number: n)
    }

    func focusNeighbor(_ dir: Direction) {
        guard let tree, let id = focused, let next = tree.neighbor(of: id, dir) else { return }
        focus(next)
    }

    func swapWithNeighbor(_ dir: Direction) {
        guard let tree, let id = focused, let other = tree.neighbor(of: id, dir) else { return }
        self.tree = tree.swapping(id, other)
        focus(id) // focus follows the moved pane
    }

    func focusPane(number n: Int) {
        guard let leaves = tree?.leaves, n >= 1, n <= leaves.count else { return }
        focus(leaves[n - 1])
    }

    private func split(_ axis: SplitAxis) {
        guard tree != nil, focused != nil else { return openFirstTerminal() }
        let pane = makeTerminal(cwd: sessionRoot)
        insert(pane, axis: axis, takeFocus: true)
        start(pane)
    }

    /// Place `pane` next to the focused pane (or as the only pane).
    private func insert(_ pane: TilePane, axis: SplitAxis, takeFocus: Bool) {
        panes[pane.paneID] = pane
        if let tree, let target = focused {
            self.tree = tree.splitting(target, axis: axis, newPane: pane.paneID)
        } else {
            tree = .leaf(pane.paneID)
            focused = pane.paneID
        }
        if takeFocus { focus(pane.paneID) } else { apply() }
    }

    // MARK: Git tile

    var gitPane: GitPane? { panes.values.lazy.compactMap { $0 as? GitPane }.first }

    /// Repo of the session folder: the git tile's fallback when the focused terminal isn't in a repo.
    private(set) var sessionRepoRoot: String?
    /// When pinned, the git tile stays on its repo instead of following focus.
    private(set) var gitPinned = false

    /// ⌘G: show the git tile next to the focused pane, or close it if it's open.
    /// Focus stays in the terminal so typing isn't interrupted.
    @objc func toggleGitTile(_ sender: Any?) {
        if let g = gitPane { gitPinned = false; return close(g.paneID) }
        insert(GitPane(), axis: .horizontal, takeFocus: false)
        let root = sessionRoot
        RepoResolver.shared.root(for: root) { [weak self] repo in
            guard let self, self.sessionRoot == root else { return }
            self.sessionRepoRoot = repo
            self.updateGitFollow()
        }
    }

    /// ⇧⌘G: open a Changes tile (repo changes attributed to terminals) next to the focused pane.
    @objc func newChangesPane(_ sender: Any?) {
        let pane = ChangesPane(
            tracker: vcs,
            label: { [weak self] in self?.paneLabel($0) },
            order: { [weak self] in self?.tree?.leaves ?? [] },
            onFocusPane: { [weak self] in self?.focus($0) })
        insert(pane, axis: .horizontal, takeFocus: true)
    }

    /// "Terminal 2 · src": ⌘-number and current directory; nil once the pane is gone.
    func paneLabel(_ id: PaneID) -> String? {
        guard let term = panes[id] as? TermPane else { return nil }
        var s = "Terminal"
        if let i = tree?.leaves.firstIndex(of: id) { s += " \(i + 1)" }
        if let cwd = term.cwd { s += " · " + (cwd as NSString).lastPathComponent }
        return s
    }

    /// ⌥⌘G: pin the git tile to the repo it currently shows (or unpin).
    @objc func togglePinGitTile(_ sender: Any?) {
        guard gitPane != nil else { return }
        gitPinned.toggle()
        if !gitPinned { updateGitFollow() }
    }

    /// Point the git tile at the focused terminal's repo, else the session repo.
    /// Focusing the git tile itself (or a terminal still resolving) leaves it where it is.
    func updateGitFollow() {
        guard let git = gitPane, !gitPinned else { return }
        if let term = focused.flatMap({ panes[$0] as? TermPane }), let root = term.repoRoot {
            git.setRepo(root)
        } else if focused.map({ panes[$0] is TermPane }) ?? true {
            git.setRepo(sessionRepoRoot)
        }
    }

    private func focusedDidChange() { updateGitFollow() }

    func close(_ id: PaneID) {
        guard let pane = panes.removeValue(forKey: id) else { return }
        // Pick the spatial neighbour before the tree changes, so focus stays local.
        let next = tree.flatMap { t in
            [.left, .up, .right, .down].lazy.compactMap { t.neighbor(of: id, $0) }.first
        }
        pane.shutdown()
        tree = tree?.removing(id)
        focused = nil
        if let next { focus(next) } else { apply() }
    }

    func focus(_ id: PaneID) {
        guard let pane = panes[id] else { return }
        let changed = focused != id
        focused = id
        apply()
        pane.focusContent()
        if changed { focusedDidChange() }
    }

    /// Terminate every pane's resources; called on app quit.
    func shutdown() {
        vcs.stop()
        panes.values.forEach { $0.shutdown() }
    }

    /// Busy activity of every live terminal, for change attribution.
    func terminalActivity() -> [TerminalActivity] {
        panes.values.compactMap { ($0 as? TermPane)?.busy.snapshot() }
    }

    // MARK: Rendering

    /// For tests: full layout passes of the tile container so far.
    var layoutPasses: Int { container.layoutPasses }
    /// For tests: push the current state to the container again, as focus changes do.
    func reapplyForTesting() { apply() }

    private func apply() {
        container.paneViews = panes.mapValues { $0 as NSView }
        container.tree = tree
        container.focused = focused
        refreshDashboard() // pane numbers follow the layout
    }

    // MARK: Dashboard

    var dashboardPane: DashboardPane? { panes.values.lazy.compactMap { $0 as? DashboardPane }.first }

    /// ⇧⌘O: overview of every terminal (below the focused pane), or close it.
    @objc func toggleDashboard(_ sender: Any?) {
        if let d = dashboardPane { return close(d.paneID) }
        let d = DashboardPane()
        d.onSelect = { [weak self] id in self?.focus(id) }
        insert(d, axis: .vertical, takeFocus: false)
    }

    /// Rebuild card data; the pane itself skips the redraw when nothing changed.
    func refreshDashboard() {
        guard let dash = dashboardPane, let leaves = tree?.leaves else { return }
        let entries = leaves.enumerated().compactMap { i, id -> DashboardPane.Entry? in
            guard let t = panes[id] as? TermPane else { return nil }
            return DashboardPane.Entry(id: id, number: i + 1, status: t.status,
                                       cwd: (t.cwd.map { ($0 as NSString).abbreviatingWithTildeInPath }) ?? "",
                                       git: t.statusBar.gitText)
        }
        dash.update(entries)
    }

    /// Return in a terminal marks it active, so fast silent commands (`sed -i`, builtins)
    /// that never show a foreground process can still be credited with their writes.
    private func installSubmitMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // 36 = Return, 76 = keypad Enter.
            guard event.keyCode == 36 || event.keyCode == 76, let self, event.window === self.view.window,
                  let responder = event.window?.firstResponder else { return event }
            let term = self.panes.values.lazy.compactMap { $0 as? TermPane }.first { $0.terminalView === responder }
            term?.busy.noteSubmit()
            return event
        }
    }

    /// Track focus changes made with the mouse. Runs only on clicks, so idle cost is zero.
    private func installClickMonitor() {
        guard clickMonitor == nil else { return }
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self, event.window === self.view.window,
                  let id = self.container.paneID(at: event.locationInWindow) else { return event }
            if id != self.focused {
                self.focused = id
                self.container.focused = id
                self.focusedDidChange()
            }
            return event
        }
    }
}

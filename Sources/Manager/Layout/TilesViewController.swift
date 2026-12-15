import AppKit
import ManagerKit

/// Right-hand tiling area: owns the tabs, each tab's layout tree, the pane objects and focus.
/// `tree` and `focused` always refer to the active tab; `panes` spans every tab, so
/// background tabs keep their shells running while detached from the view hierarchy.
final class TilesViewController: NSViewController {
    private let container = TileContainerView()
    let tabBar = TabBarView()
    private var tabBarHeight: NSLayoutConstraint!
    private(set) var tabs = TabSet()
    private(set) var panes: [PaneID: TilePane] = [:]
    private var clickMonitor: Any?
    private var keyMonitor: Any?
    /// Attributes session-repo changes to terminals; shared by every Changes tile.
    let vcs = VCSTracker()

    private(set) var tree: LayoutNode? {
        get { tabs.active.tree }
        set { tabs.active.tree = newValue }
    }
    private(set) var focused: PaneID? {
        get { tabs.active.focused }
        set { tabs.active.focused = newValue }
    }
    /// ⌃⌥-drag to move tiles.
    private(set) lazy var drag = TileDragController(tiles: self, container: container)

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
        container.onSizeChange = { [weak self] in self?.drag.cancel() }
        container.onRatioChange = { [weak self] path, ratio in
            guard let self, let tree = self.tree else { return }
            self.tree = tree.settingRatio(ratio, at: path)
            self.container.tree = self.tree
        }
        tabBar.onSelect = { [weak self] i in self?.selectTab(i) }
        tabBar.onClose = { [weak self] i in self?.closeTab(at: i) }
        tabBar.onNew = { [weak self] in self?.newTab(nil) }

        let root = NSView()
        for v in [tabBar, container] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        tabBarHeight = tabBar.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            tabBar.topAnchor.constraint(equalTo: root.topAnchor),
            tabBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            tabBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tabBarHeight,
            container.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            container.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        tabBar.isHidden = true
        view = root
    }

    /// Sends notifications about terminals the user isn't looking at (set by the app).
    var notifier: Notifier?
    /// Optional AI summaries (set by the app; inert unless enabled in config).
    var haiku: HaikuSummarizer?

    /// Pane ▸ Mute AI Summary: exclude the focused terminal from Haiku summaries.
    @objc func toggleAIMute(_ sender: Any?) {
        guard let t = focused.flatMap({ panes[$0] as? TermPane }) else { return }
        t.aiMuted.toggle()
        if t.aiMuted { haiku?.forget(t.paneID) }
    }

    /// When true (launcher showing), don't spawn a shell until a workspace is chosen.
    var deferFirstTerminal = false

    override func viewDidAppear() {
        super.viewDidAppear()
        if tree == nil && !deferFirstTerminal { openFirstTerminal() }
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

    private func makeTerminal(id: PaneID = PaneID(), cwd: String, command: String? = nil) -> TermPane {
        let pane = TermPane(id: id, spec: TermSpec(cwd: cwd, startupCommand: command))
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
        pane.onSummaryChange = { [weak self] pane, old, finished in
            self?.notifier?.summaryChanged(pane, from: old, finishedDuration: finished)
            self?.haiku?.statusChanged(pane)
        }
        pane.onCwdChange = { [weak self] _ in self?.updateTabBar() }
        return pane
    }

    private func start(_ pane: TilePane) {
        guard let term = pane as? TermPane else { return }
        let base = ProcessInfo.processInfo.environment
        let shell = TermPane.loginShell
        // Shell integration so `claude` launched here uses this terminal's model.
        let model = ModelCoordinator.shared.sessionEnvironment(
            for: term.paneID, shell: shell, base: base, globalEnv: globalEnv)
        // Prompt editing chains behind it: zsh honours one ZDOTDIR (see ZshShimChain).
        let session = ZshShimChain.compose(session: model,
                                           promptShim: PromptIntegration.directory(shell: shell, base: base),
                                           userZDOTDIR: globalEnv["ZDOTDIR"] ?? base["ZDOTDIR"])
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

    // MARK: Tabs

    /// ⌘T: a new tab with one terminal in the session folder.
    @objc func newTab(_ sender: Any?) {
        tabs.add()
        openFirstTerminal()
    }

    /// ⇧⌘W: close the active tab and every pane in it.
    @objc func closeTab(_ sender: Any?) { closeTab(at: tabs.activeIndex) }

    @objc func selectNextTab(_ sender: Any?) {
        guard tabs.count > 1 else { return }
        tabs.selectNext()
        activateTab()
    }

    @objc func selectPreviousTab(_ sender: Any?) {
        guard tabs.count > 1 else { return }
        tabs.selectPrevious()
        activateTab()
    }

    func selectTab(_ index: Int) {
        guard index != tabs.activeIndex, tabs.tabs.indices.contains(index) else { return }
        tabs.select(index)
        activateTab()
    }

    func closeTab(at index: Int) {
        guard tabs.tabs.indices.contains(index) else { return }
        let tab = tabs.tabs[index]
        for id in tab.tree?.leaves ?? [] { panes.removeValue(forKey: id)?.shutdown() }
        let wasActive = index == tabs.activeIndex
        tabs.remove(tab.id)
        if wasActive { activateTab() } else { apply() }
    }

    /// Show the (newly) active tab and give its focused pane the keyboard.
    private func activateTab() {
        apply()
        if let id = focused, let pane = panes[id] { pane.focusContent() }
        focusedDidChange()
    }

    private func tabTitle(_ tab: TabState) -> String {
        let pane = tab.focused.flatMap { panes[$0] } ?? tab.tree?.leaves.first.flatMap { panes[$0] }
        if let term = pane as? TermPane, let cwd = term.cwd {
            return cwd == NSHomeDirectory() ? "~" : (cwd as NSString).lastPathComponent
        }
        return pane is GitPane ? "Git" : "Terminal"
    }

    private func updateTabBar() {
        tabBar.show(titles: tabs.tabs.map(tabTitle), active: tabs.activeIndex)
        let visible = tabs.count > 1
        if tabBar.isHidden == visible {
            tabBar.isHidden = !visible
            tabBarHeight.constant = visible ? TabBarView.height : 0
        }
    }

    // MARK: Git tile

    /// The git tile of the active tab (each tab can have its own).
    var gitPane: GitPane? { tree?.leaves.lazy.compactMap { self.panes[$0] as? GitPane }.first }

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

    private func focusedDidChange() {
        updateGitFollow()
        updateTabBar()
    }

    func close(_ id: PaneID) {
        guard let pane = panes.removeValue(forKey: id) else { return }
        notifier?.forget(id)
        if drag.draggedPane == id { drag.cancel() }
        haiku?.forget(id)
        pane.shutdown()
        guard let index = tabs.index(containing: id) else { return apply() }
        let hadFocus = tabs.tabs[index].focused == id
        tabs.update(index) { tab in
            // Pick the spatial neighbour before the tree changes, so focus stays local.
            let next = tab.tree.flatMap { t in
                [.left, .up, .right, .down].lazy.compactMap { t.neighbor(of: id, $0) }.first
            }
            tab.tree = tab.tree?.removing(id)
            if tab.focused == id { tab.focused = next ?? tab.tree?.leaves.first }
        }
        let isActive = index == tabs.activeIndex
        // An emptied tab disappears, unless it is the only one (then the area just stays empty).
        if tabs.tabs[index].tree == nil, tabs.count > 1 {
            tabs.remove(tabs.tabs[index].id)
            return isActive ? activateTab() : apply()
        }
        // Focus stays where it was unless the closed pane had it.
        guard isActive, let f = focused else { return apply() }
        focus(f)
        if hadFocus { focusedDidChange() }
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

    /// Commit a drag-and-drop: one layout pass, focus on the moved tile.
    func applyDrop(_ newTree: LayoutNode, focusing id: PaneID) {
        if newTree != tree { tree = newTree }
        focus(id)
    }

    /// Container size and frames, for the self-test.
    var containerBounds: NSRect { container.bounds }

    // MARK: Rendering

    /// For tests: full layout passes of the tile container so far.
    var layoutPasses: Int { container.layoutPasses }
    /// For tests: push the current state to the container again, as focus changes do.
    func reapplyForTesting() { apply() }

    /// Attach only the active tab's panes; the rest stay alive but off-screen.
    private func apply() {
        let visible = Set(tree?.leaves ?? [])
        container.paneViews = panes.filter { visible.contains($0.key) }.mapValues { $0 as NSView }
        container.tree = tree
        container.focused = focused
        refreshDashboard() // pane numbers follow the layout
        updateTabBar()
    }

    // MARK: Dashboard

    /// The dashboard of the active tab (each tab can have its own; it lists that tab's terminals).
    var dashboardPane: DashboardPane? { tree?.leaves.lazy.compactMap { self.panes[$0] as? DashboardPane }.first }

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
                                       git: t.statusBar.gitText, ai: t.aiSummary)
        }
        dash.update(entries)
    }

    /// Return in a terminal marks it active, so fast silent commands (`sed -i`, builtins)
    /// that never show a foreground process can still be credited with their writes.
    private func installSubmitMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // A tile drag in progress owns the keyboard (Esc cancels).
            if let self, self.drag.handleKeyDown(event) { return nil }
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
        // Installed once and never removed (see TileDragController): also feeds tile drags.
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            // During a tile drag, drags and the release belong to it (and a release is not a
            // text selection, so it must not re-anchor one).
            if event.type != .leftMouseDown, let self, self.drag.handleMouse(event) { return nil }
            if event.type == .leftMouseDragged { return event }
            if event.type == .leftMouseUp {
                TermPane.lastMouseUp = (event.window, event.locationInWindow)
                return event
            }
            guard let self, event.window === self.view.window else { return event }
            // ⌃⌥-press on a tile starts a drag; swallow it so the pane never sees the click.
            if self.drag.shouldCapture(event) { return nil }
            guard let id = self.container.paneID(at: event.locationInWindow) else { return event }
            if id != self.focused {
                self.focused = id
                self.container.focused = id
                self.focusedDidChange()
            }
            return event
        }
    }
}

// MARK: Workspaces (save / restore layouts)

extension TilesViewController {
    /// The current layout with what each tile is, for saving. Tiles of kinds that can't be
    /// recreated are dropped from the tree so the saved layout is always valid.
    /// With `captureRunningCommands` (templates), a terminal running a job records that job's
    /// command line with autostart, so the template recreates the running setup.
    func snapshotLayout(captureRunningCommands: Bool = false) -> SavedLayout? {
        guard var tree else { return nil }
        var specs: [String: PaneSpec] = [:]
        for id in tree.leaves {
            switch panes[id] {
            case let t as TermPane:
                let running = captureRunningCommands ? t.foreground.map { ProcArgs.shellCommand($0.argv) } : nil
                let cmd = running.flatMap { $0.isEmpty ? nil : $0 } ?? t.spec.startupCommand
                specs[id.uuidString] = PaneSpec(kind: .terminal, cwd: t.cwd ?? t.spec.cwd,
                                                command: cmd, autostart: cmd != nil)
            case is GitPane: specs[id.uuidString] = PaneSpec(kind: .git)
            case is DashboardPane: specs[id.uuidString] = PaneSpec(kind: .dashboard)
            default:
                guard let pruned = tree.removing(id) else { return nil }
                tree = pruned
            }
        }
        return SavedLayout(tree: tree, panes: specs)
    }

    /// Replace every tile with `layout` (nil/invalid → one terminal) rooted at `root`.
    /// Terminals start in their saved folder (falling back to `root` if it's gone) and only
    /// re-run commands marked autostart.
    func loadLayout(_ layout: SavedLayout?, root: String) {
        panes.values.forEach { $0.shutdown() }
        panes = [:]
        tree = nil
        focused = nil
        gitPinned = false
        sessionRoot = root
        deferFirstTerminal = false

        guard let layout, layout.isValid, !layout.tree.leaves.isEmpty else {
            openFirstTerminal()
            return
        }
        var terminals: [TermPane] = []
        for id in layout.tree.leaves {
            guard let spec = layout.spec(for: id) else { continue }
            switch spec.kind {
            case .terminal:
                var isDir: ObjCBool = false
                let cwd = spec.cwd.flatMap { FileManager.default.fileExists(atPath: $0, isDirectory: &isDir) && isDir.boolValue ? $0 : nil } ?? root
                let t = makeTerminal(id: id, cwd: cwd, command: spec.autostart ? spec.command : nil)
                panes[id] = t
                terminals.append(t)
            case .git:
                panes[id] = GitPane(id: id)
            case .dashboard:
                let d = DashboardPane(id: id)
                d.onSelect = { [weak self] id in self?.focus(id) }
                panes[id] = d
            }
        }
        tree = layout.tree
        apply()
        terminals.forEach { start($0) }
        if let first = terminals.first?.paneID ?? layout.tree.leaves.first { focus(first) }
        if gitPane != nil {
            RepoResolver.shared.root(for: root) { [weak self] repo in
                guard let self, self.sessionRoot == root else { return }
                self.sessionRepoRoot = repo
                self.updateGitFollow()
            }
        }
    }
}

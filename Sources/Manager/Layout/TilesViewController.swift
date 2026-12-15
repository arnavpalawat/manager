import AppKit
import ManagerKit

/// Right-hand tiling area: owns the layout tree, the pane objects and focus.
final class TilesViewController: NSViewController {
    private let container = TileContainerView()
    private(set) var tree: LayoutNode?
    private(set) var panes: [PaneID: TilePane] = [:]
    private(set) var focused: PaneID?
    private var clickMonitor: Any?

    /// User-defined env applied to every terminal (wired to the config store later).
    var globalEnv: [String: String] = [:]
    /// Folder chosen for the session; new terminals start here.
    var sessionRoot: String = NSHomeDirectory()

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
        installClickMonitor()
    }

    deinit {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
    }

    // MARK: Pane creation

    private func makeTerminal(cwd: String, command: String? = nil) -> TermPane {
        let pane = TermPane(spec: TermSpec(cwd: cwd, startupCommand: command))
        pane.onExit = { [weak self] pane, code in
            // Clean exits (e.g. typing `exit`) close the tile; failures stay visible.
            if code == 0 { self?.close(pane.paneID) }
        }
        return pane
    }

    private func start(_ pane: TilePane) {
        (pane as? TermPane)?.start(
            environment: EnvBuilder.build(base: ProcessInfo.processInfo.environment, global: globalEnv))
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

    /// ⌘G: show the git tile next to the focused pane, or close it if it's open.
    /// Focus stays in the terminal so typing isn't interrupted.
    @objc func toggleGitTile(_ sender: Any?) {
        if let g = gitPane { return close(g.paneID) }
        let pane = GitPane()
        insert(pane, axis: .horizontal, takeFocus: false)
        pane.setRepo(GitRepo.root(for: sessionRoot))
    }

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
        focused = id
        apply()
        pane.focusContent()
    }

    /// Terminate every pane's resources; called on app quit.
    func shutdown() {
        panes.values.forEach { $0.shutdown() }
    }

    // MARK: Rendering

    private func apply() {
        container.paneViews = panes.mapValues { $0 as NSView }
        container.tree = tree
        container.focused = focused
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
            }
            return event
        }
    }
}

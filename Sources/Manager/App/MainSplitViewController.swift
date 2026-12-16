import AppKit

/// Root layout: explorer (left ⅓) | tiling area (right ⅔).
final class MainSplitViewController: NSSplitViewController {
    let explorerItem: NSSplitViewItem
    let tilesItem: NSSplitViewItem
    let explorer = ExplorerViewController()
    let tiles = TilesViewController()

    init() {
        // Plain item, not `sidebarWithViewController`: the sidebar style adds a vibrancy
        // blur that keeps the window server compositing. Flat colour is free.
        explorerItem = NSSplitViewItem(viewController: explorer)
        explorerItem.canCollapse = true
        explorerItem.minimumThickness = 180
        // Hold the width you drag it to. A plain item holds at 250, so any content in the tiles
        // area hugging at 251 (labels do by default) shrinks the tiles to their minimum and the
        // explorer springs back to its widest. Sidebar items hold at 260; match that.
        explorerItem.holdingPriority = NSLayoutConstraint.Priority(260)
        tilesItem = NSSplitViewItem(viewController: tiles)
        tilesItem.minimumThickness = 320
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        addSplitViewItem(explorerItem)
        addSplitViewItem(tilesItem)
        explorer.setRoot(tiles.sessionRoot)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        // Initial ⅓ | ⅔ proportion (only once; user resizing wins afterwards).
        if !didSetInitialRatio {
            didSetInitialRatio = true
            splitView.setPosition(view.bounds.width / 3, ofDividerAt: 0)
        }
    }
    private var didSetInitialRatio = false

    @objc func toggleExplorer(_ sender: Any?) {
        explorerItem.animator().isCollapsed.toggle()
    }

    /// ⌘O: choose the session folder. The explorer re-roots there and new terminals start there;
    /// existing terminals keep running where they are.
    /// ⌘O. With workspaces installed this switches workspace (saving the current layout);
    /// otherwise it just re-roots the explorer and new terminals.
    @objc func openFolder(_ sender: Any?) {
        chooseFolder { [weak self] path in
            guard let self, let path else { return }
            if let open = self.onFolderChosen { open(path) } else { self.setSessionRoot(path) }
        }
    }

    /// Set by the workspace controller.
    var onFolderChosen: ((String) -> Void)?

    /// Folder picker as a sheet; nil when cancelled.
    func chooseFolder(_ completion: @escaping (String?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        guard let window = view.window else { return completion(nil) }
        panel.beginSheetModal(for: window) { response in
            completion(response == .OK ? panel.url?.path : nil)
        }
    }

    /// Re-root this window: explorer, new terminals and git tracking. Running terminals stay.
    func setSessionRoot(_ path: String) {
        tiles.sessionRoot = path
        explorer.setRoot(path)
        view.window?.title = "Manager — " + (path as NSString).abbreviatingWithTildeInPath
        onSessionRootChange?(path)
    }

    /// Set by the app delegate: keeps the toolbar's folder picker in step.
    var onSessionRootChange: ((String) -> Void)?

    /// Folder picker, then re-root only (the toolbar's "Choose Folder…").
    @objc func chooseSessionRoot(_ sender: Any?) {
        chooseFolder { [weak self] path in
            guard let self, let path else { return }
            self.setSessionRoot(path)
        }
    }
}

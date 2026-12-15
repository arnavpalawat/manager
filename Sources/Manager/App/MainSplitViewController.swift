import AppKit

/// Root layout: explorer (left ⅓) | tiling area (right ⅔).
final class MainSplitViewController: NSSplitViewController {
    let explorerItem: NSSplitViewItem
    let tilesItem: NSSplitViewItem
    let explorer = FileTreeViewController()
    let tiles = TilesViewController()

    init() {
        // Plain item, not `sidebarWithViewController`: the sidebar style adds a vibrancy
        // blur that keeps the window server compositing. Flat colour is free.
        explorerItem = NSSplitViewItem(viewController: explorer)
        explorerItem.canCollapse = true
        explorerItem.minimumThickness = 180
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
}

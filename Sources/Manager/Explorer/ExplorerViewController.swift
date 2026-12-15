import AppKit

/// Left panel: file tree on top, read-only viewer below.
final class ExplorerViewController: NSSplitViewController {
    let tree = FileTreeViewController()
    let viewer = CodeViewerViewController()
    let quickOpen = QuickOpenController()

    override func viewDidLoad() {
        super.viewDidLoad()
        splitView.isVertical = false
        splitView.dividerStyle = .thin
        let treeItem = NSSplitViewItem(viewController: tree)
        treeItem.minimumThickness = 80
        let viewerItem = NSSplitViewItem(viewController: viewer)
        viewerItem.minimumThickness = 80
        viewerItem.canCollapse = true
        addSplitViewItem(treeItem)
        addSplitViewItem(viewerItem)
        tree.onOpenFile = { [weak self] path in self?.viewer.open(path) }
        quickOpen.onOpen = { [weak self] path in self?.viewer.open(path) }
        viewer.fallbackPath = { [weak self] in self?.tree.rootPath }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if !didSetInitialRatio {
            didSetInitialRatio = true
            splitView.setPosition(view.bounds.height * 0.4, ofDividerAt: 0)
        }
    }
    private var didSetInitialRatio = false

    func setRoot(_ path: String) { tree.setRoot(path) }

    @objc func showQuickOpen(_ sender: Any?) {
        guard let window = view.window else { return }
        quickOpen.show(root: tree.rootPath, over: window)
    }
}

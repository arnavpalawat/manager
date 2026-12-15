import AppKit

/// Left panel: file tree on top, read-only viewer below.
final class ExplorerViewController: NSSplitViewController {
    let tree = FileTreeViewController()
    let viewer = CodeViewerViewController()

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
}

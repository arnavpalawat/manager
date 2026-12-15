import AppKit

/// Root layout: explorer (left ⅓) | tiling area (right ⅔).
final class MainSplitViewController: NSSplitViewController {
    let explorerItem: NSSplitViewItem
    let tilesItem: NSSplitViewItem

    init() {
        explorerItem = NSSplitViewItem(sidebarWithViewController: PlaceholderViewController(label: "Explorer"))
        explorerItem.canCollapse = true
        explorerItem.minimumThickness = 180
        tilesItem = NSSplitViewItem(viewController: PlaceholderViewController(label: "Terminals"))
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

/// Temporary content until real panes land.
final class PlaceholderViewController: NSViewController {
    private let label: String
    init(label: String) { self.label = label; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let text = NSTextField(labelWithString: label)
        text.textColor = .secondaryLabelColor
        text.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        root.addSubview(text)
        NSLayoutConstraint.activate([
            text.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            text.centerYAnchor.constraint(equalTo: root.centerYAnchor),
        ])
        view = root
    }
}

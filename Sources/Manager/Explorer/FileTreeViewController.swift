import AppKit
import ManagerKit

/// Reference-typed node so NSOutlineView can track identity across reloads.
final class FileItem {
    let entry: DirEntry
    /// nil until the folder is expanded (lazy).
    var children: [FileItem]?
    init(_ entry: DirEntry) { self.entry = entry }

    func loadChildren() {
        children = DirectoryLister.list(entry.path).map(FileItem.init)
    }
}

/// VS Code–style lazy file tree. Directories are listed only when expanded,
/// and re-listed on every expand so the tree never goes stale.
final class FileTreeViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private let outline = NSOutlineView()
    private(set) var rootItems: [FileItem] = []
    private(set) var rootPath: String = NSHomeDirectory()

    /// Single click on a file.
    var onOpenFile: ((String) -> Void)?

    private static let cellID = NSUserInterfaceItemIdentifier("FileCell")
    private static let folderIcon = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil)
    private static let fileIcon = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)

    override func loadView() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.rowHeight = 20
        outline.indentationPerLevel = 12
        outline.style = .sourceList
        outline.backgroundColor = Theme.sidebarBackground
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(clicked)

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        view = scroll
    }

    func setRoot(_ path: String) {
        rootPath = path
        rootItems = DirectoryLister.list(path).map(FileItem.init)
        outline.reloadData()
    }

    /// For tests: expand or collapse as a click would.
    func setExpanded(_ item: FileItem, _ expanded: Bool) {
        expanded ? outline.expandItem(item) : outline.collapseItem(item)
    }

    @objc private func clicked() {
        guard let item = outline.item(atRow: outline.clickedRow) as? FileItem else { return }
        if item.entry.isDirectory {
            outline.isItemExpanded(item) ? outline.collapseItem(item) : outline.expandItem(item)
        } else {
            onOpenFile?(item.entry.path)
        }
    }

    // MARK: Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let item = item as? FileItem else { return rootItems.count }
        if item.children == nil { item.loadChildren() }
        return item.children?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let item = item as? FileItem else { return rootItems[index] }
        return item.children![index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? FileItem)?.entry.isDirectory ?? false
    }

    // MARK: Delegate

    func outlineViewItemWillExpand(_ notification: Notification) {
        // Re-list on every expand: cheap, and picks up files created since last time.
        (notification.userInfo?["NSObject"] as? FileItem)?.loadChildren()
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        // Drop the subtree so collapsed folders hold no memory.
        (notification.userInfo?["NSObject"] as? FileItem)?.children = nil
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? FileItem else { return nil }
        let cell = outlineView.makeView(withIdentifier: Self.cellID, owner: nil) as? NSTableCellView ?? makeCell()
        cell.textField?.stringValue = item.entry.name
        cell.imageView?.image = item.entry.isDirectory ? Self.folderIcon : Self.fileIcon
        let alpha: CGFloat = item.entry.isIgnored ? 0.45 : 1
        cell.textField?.textColor = Theme.sidebarText.withAlphaComponent(alpha)
        cell.imageView?.contentTintColor = (item.entry.isDirectory ? Theme.folderTint : Theme.sidebarText)
            .withAlphaComponent(alpha * 0.85)
        return cell
    }

    private func makeCell() -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = Self.cellID
        let image = NSImageView()
        image.translatesAutoresizingMaskIntoConstraints = false
        image.symbolConfiguration = .init(pointSize: 11, weight: .regular)
        let text = NSTextField(labelWithString: "")
        text.translatesAutoresizingMaskIntoConstraints = false
        text.font = .systemFont(ofSize: 12)
        text.lineBreakMode = .byTruncatingMiddle
        cell.addSubview(image)
        cell.addSubview(text)
        cell.imageView = image
        cell.textField = text
        NSLayoutConstraint.activate([
            image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            image.widthAnchor.constraint(equalToConstant: 16),
            text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 4),
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
}

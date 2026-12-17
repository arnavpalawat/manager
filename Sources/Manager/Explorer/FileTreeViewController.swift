import AppKit
import ManagerKit

/// Reference-typed node so NSOutlineView can track identity across reloads.
final class FileItem {
    let entry: DirEntry
    /// nil until the folder's listing arrives (lazy).
    var children: [FileItem]?
    /// Bumped on every expand/collapse; a listing for an older generation is stale.
    var generation = 0
    init(_ entry: DirEntry) { self.entry = entry }
}

/// VS Code–style lazy file tree. Directories are listed only when expanded,
/// and re-listed on every expand so the tree never goes stale.
/// Listing (directory read + `git check-ignore`) runs off the main thread;
/// rows and their ignore dimming arrive together in one reload.
final class FileTreeViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private let outline = NSOutlineView()
    private(set) var rootItems: [FileItem] = []
    private(set) var rootPath: String = NSHomeDirectory()
    private var rootGeneration = 0
    /// Set while a listing is applied, so the reload's own itemWillExpand doesn't list again.
    private var isApplyingListing = false

    /// Serial: listings complete in request order and fast clicking can't fan out threads.
    private let listQueue = DispatchQueue(label: "manager.explorer.list", qos: .userInitiated)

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
        rootGeneration += 1
        let generation = rootGeneration
        list(path, insideIgnored: false) { [weak self] entries in
            guard let self, generation == self.rootGeneration else { return }
            self.rootItems = entries.map(FileItem.init)
            self.outline.reloadData()
        }
    }

    /// Fetch children of an expanding folder; dropped if it collapsed (or the root changed) meanwhile.
    private func loadChildren(of item: FileItem) {
        item.generation += 1
        let generation = item.generation
        list(item.entry.path, insideIgnored: item.entry.isIgnored) { [weak self, weak item] entries in
            guard let self, let item, generation == item.generation,
                  self.outline.row(forItem: item) >= 0, self.outline.isItemExpanded(item) else { return }
            item.children = entries.map(FileItem.init)
            // Reloading an expanded item re-sends itemWillExpand; that is not a new expand.
            self.isApplyingListing = true
            self.outline.reloadItem(item, reloadChildren: true)
            self.isApplyingListing = false
        }
    }

    private func list(_ dir: String, insideIgnored: Bool, completion: @escaping ([DirEntry]) -> Void) {
        listingCount += 1
        listQueue.async {
            let entries = DirectoryLister.list(dir, insideIgnored: insideIgnored)
            DispatchQueue.main.async { completion(entries) }
        }
    }

    /// For tests/bench: resumes once every listing requested so far has been applied.
    /// (The serial queue runs this after them; their main-queue hops were enqueued first.)
    func settled() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            listQueue.async { DispatchQueue.main.async { c.resume() } }
        }
    }

    /// For tests: the outline, to inspect rows and expansion.
    var outlineForTesting: NSOutlineView { outline }
    /// For tests: directory listings requested so far.
    private(set) var listingCount = 0

    /// For tests: expand or collapse as a click would.
    func setExpanded(_ item: FileItem, _ expanded: Bool) {
        expanded ? outline.expandItem(item) : outline.collapseItem(item)
    }

    @objc private func clicked() {
        let point = outline.convert(NSApp.currentEvent?.locationInWindow ?? .zero, from: nil)
        handleClick(row: outline.clickedRow, clickCount: NSApp.currentEvent?.clickCount ?? 1, at: point)
    }

    /// One toggle per click. The second click of a double-click already toggled on its first,
    /// and the disclosure arrow expands/collapses by itself; acting on either undoes the click.
    func handleClick(row: Int, clickCount: Int, at point: NSPoint) {
        guard clickCount == 1, let item = outline.item(atRow: row) as? FileItem else { return }
        if item.entry.isDirectory {
            if outline.frameOfOutlineCell(atRow: row).contains(point) { return }
            outline.isItemExpanded(item) ? outline.collapseItem(item) : outline.expandItem(item)
        } else {
            onOpenFile?(item.entry.path)
        }
    }

    // MARK: Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let item = item as? FileItem else { return rootItems.count }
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
        // Re-list on every expand: picks up files created since last time.
        guard !isApplyingListing else { return }
        if let item = notification.userInfo?["NSObject"] as? FileItem { loadChildren(of: item) }
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        // Drop the subtree so collapsed folders hold no memory; invalidate any in-flight listing.
        guard let item = notification.userInfo?["NSObject"] as? FileItem else { return }
        item.children = nil
        item.generation += 1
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

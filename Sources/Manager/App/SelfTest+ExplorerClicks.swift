import AppKit

/// Opening a folder lists it once and shows its files as rows; clicks toggle a folder once,
/// never on the second click of a double-click or on the disclosure arrow (AppKit's own).
extension SelfTest {
    static func explorerClickChecks(_ explorerVC: ExplorerViewController) async {
        let tree = explorerVC.tree
        let outline = tree.outlineForTesting
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("selftest-clicks-\(getpid())")
        let folder = (base as NSString).appendingPathComponent("folder")
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for name in ["a.txt", "b.txt"] {
            FileManager.default.createFile(atPath: (folder as NSString).appendingPathComponent(name), contents: Data())
        }
        defer { try? FileManager.default.removeItem(atPath: base) }
        let original = tree.rootPath
        defer { tree.setRoot(original) }

        tree.setRoot(base)
        await tree.settled()
        guard let item = tree.rootItems.first(where: { $0.entry.name == "folder" }) else {
            return check("click test folder is listed", false)
        }
        let row = outline.row(forItem: item)
        func settle() async {
            for _ in 0..<5 { // a relisting loop would keep going across these rounds
                try? await Task.sleep(nanoseconds: 50_000_000)
                await tree.settled()
            }
        }
        func shownRows() -> Int { outline.numberOfRows - tree.rootItems.count }

        let before = tree.listingCount
        tree.setExpanded(item, true)
        await settle()
        check("opening a folder lists it once", tree.listingCount - before == 1)
        check("an opened folder shows its files", outline.isItemExpanded(item) && shownRows() == 2)
        tree.setExpanded(item, false)

        let label = NSPoint(x: outline.rect(ofRow: row).maxX - 20, y: outline.rect(ofRow: row).midY)
        tree.handleClick(row: row, clickCount: 1, at: label)
        await settle()
        check("one click on a folder opens it", outline.isItemExpanded(item) && shownRows() == 2)
        tree.handleClick(row: row, clickCount: 2, at: label)
        await settle()
        check("a double-click's second click leaves the folder open", outline.isItemExpanded(item))
        tree.handleClick(row: row, clickCount: 1, at: label)
        await settle()
        check("another click closes the folder", !outline.isItemExpanded(item) && shownRows() == 0)

        let arrow = outline.frameOfOutlineCell(atRow: row)
        tree.handleClick(row: row, clickCount: 1, at: NSPoint(x: arrow.midX, y: arrow.midY))
        check("a click on the disclosure arrow is left to AppKit", !arrow.isEmpty && !outline.isItemExpanded(item))
    }
}

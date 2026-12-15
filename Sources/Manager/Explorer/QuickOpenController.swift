import AppKit
import ManagerKit

/// ⌘P fuzzy file finder. The file index is built when the panel opens and
/// released when it closes, so it costs nothing while hidden.
final class QuickOpenController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSWindowDelegate {
    private var panel: NSPanel?
    private let search = NSSearchField()
    private let table = NSTableView()
    private var files: [String] = []
    private var results: [String] = []
    private var root = ""

    var onOpen: ((String) -> Void)?

    func show(root: String, over window: NSWindow) {
        self.root = root
        files = FileIndex.files(under: root)
        results = FuzzyMatcher.rank("", files)
        let panel = self.panel ?? makePanel()
        self.panel = panel
        search.stringValue = ""
        table.reloadData()
        selectRow(0)
        let f = window.frame
        panel.setFrameTopLeftPoint(NSPoint(x: f.midX - panel.frame.width / 2, y: f.maxY - 60))
        window.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(search)
    }

    func close() {
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        files = []   // free the index
        results = []
        table.reloadData() // keep the table in sync, or it may ask for stale rows
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 360),
                        styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = false
        p.appearance = NSAppearance(named: .darkAqua)
        p.delegate = self

        search.placeholderString = "Go to file…"
        search.delegate = self
        search.translatesAutoresizingMaskIntoConstraints = false

        let col = NSTableColumn(identifier: .init("path"))
        table.addTableColumn(col)
        table.headerView = nil
        table.rowHeight = 22
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openSelected)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let root = NSView()
        root.addSubview(search)
        root.addSubview(scroll)
        NSLayoutConstraint.activate([
            search.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            search.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            search.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        p.contentView = root
        return p
    }

    private func selectRow(_ i: Int) {
        guard !results.isEmpty else { return }
        let r = max(0, min(results.count - 1, i))
        table.selectRowIndexes([r], byExtendingSelection: false)
        table.scrollRowToVisible(r)
    }

    @objc private func openSelected() {
        let r = table.selectedRow
        guard r >= 0, r < results.count else { return }
        let path = (root as NSString).appendingPathComponent(results[r])
        close()
        onOpen?(path)
    }

    // MARK: Search field

    func controlTextDidChange(_ obj: Notification) {
        results = FuzzyMatcher.rank(search.stringValue, files)
        table.reloadData()
        selectRow(0)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.moveDown(_:)): selectRow(table.selectedRow + 1); return true
        case #selector(NSResponder.moveUp(_:)): selectRow(table.selectedRow - 1); return true
        case #selector(NSResponder.insertNewline(_:)): openSelected(); return true
        case #selector(NSResponder.cancelOperation(_:)): close(); return true
        default: return false
        }
    }

    func windowDidResignKey(_ notification: Notification) { close() }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < results.count else { return nil }
        let id = NSUserInterfaceItemIdentifier("QO")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTextField ?? {
            let t = NSTextField(labelWithString: "")
            t.identifier = id
            t.lineBreakMode = .byTruncatingHead
            return t
        }()
        let rel = results[row]
        let name = (rel as NSString).lastPathComponent
        let dir = (rel as NSString).deletingLastPathComponent
        let s = NSMutableAttributedString(string: name, attributes: [.font: NSFont.systemFont(ofSize: 13),
                                                                       .foregroundColor: NSColor.labelColor])
        if !dir.isEmpty {
            s.append(NSAttributedString(string: "  " + dir, attributes: [.font: NSFont.systemFont(ofSize: 11),
                                                                          .foregroundColor: NSColor.secondaryLabelColor]))
        }
        cell.attributedStringValue = s
        return cell
    }

    /// For tests.
    var currentResults: [String] { results }
    func setQuery(_ q: String) { search.stringValue = q; controlTextDidChange(Notification(name: .init(""))) }
}

import AppKit
import ManagerKit

/// Owns `workspaces.json`: which folders were used and their last layouts.
/// Switching folders saves the current layout first, then restores (or builds) the next.
final class WorkspaceController: NSObject, NSMenuDelegate {
    let store: JSONStore
    private weak var main: MainSplitViewController?
    private(set) var list = WorkspaceList()
    /// Folder whose layout is currently on screen (saved on switch and on quit).
    private(set) var currentRoot: String?
    static let file = "workspaces.json"

    init(store: JSONStore, main: MainSplitViewController) {
        self.store = store
        self.main = main
        super.init()
        list = store.load(WorkspaceList.self, from: Self.file) ?? WorkspaceList()
        list.pruneMissing()
    }

    /// Adopt whatever is on screen as the current workspace (when no launcher was shown).
    func adoptCurrent(root: String) { currentRoot = root }

    /// Open `root`, using `layout` if given (a template), else its saved layout, else one terminal.
    func open(_ root: String, layout: SavedLayout? = nil) {
        guard let main else { return }
        saveCurrent()
        let restored = layout ?? list.workspace(for: root)?.layout
        main.setSessionRoot(root)
        main.tiles.loadLayout(restored, root: root)
        currentRoot = root
        list.touch(root, layout: restored)
        persist()
    }

    /// Record the on-screen layout for the current folder.
    func saveCurrent() {
        guard let root = currentRoot, let main else { return }
        list.touch(root, layout: main.tiles.snapshotLayout())
        persist()
    }

    private func persist() {
        do { try store.save(list, to: Self.file) }
        catch { NSLog("Manager: could not save workspaces: \(error)") }
    }

    // MARK: Open Recent menu (built lazily when opened)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        for ws in list.items {
            let item = NSMenuItem(title: ws.name, action: #selector(openRecent(_:)), keyEquivalent: "")
            item.toolTip = ws.root
            item.representedObject = ws.root
            item.target = self
            menu.addItem(item)
        }
        if list.items.isEmpty {
            menu.addItem(NSMenuItem(title: "No Recent Workspaces", action: nil, keyEquivalent: ""))
        }
    }

    @objc private func openRecent(_ sender: NSMenuItem) {
        guard let root = sender.representedObject as? String else { return }
        open(root)
    }

    // MARK: Launcher

    private var launcher: LauncherSheet?

    /// Shown at launch: pick a recent workspace or a folder. No shell starts until a choice is made.
    func showLauncher(over window: NSWindow) {
        let sheet = LauncherSheet(recents: list.items)
        sheet.onChoose = { [weak self, weak window] root in
            guard let self, let window else { return }
            if let sheetWindow = self.launcher?.window { window.endSheet(sheetWindow) }
            self.launcher = nil
            self.open(root ?? NSHomeDirectory())
        }
        sheet.onOpenFolder = { [weak self, weak window] in
            guard let self, let window else { return }
            if let sheetWindow = self.launcher?.window { window.endSheet(sheetWindow) }
            self.launcher = nil
            self.main?.chooseFolder { root in self.open(root ?? NSHomeDirectory()) }
        }
        launcher = sheet
        window.beginSheet(sheet.window)
    }

    var isLauncherVisible: Bool { launcher != nil }

    /// For tests: dismiss as if "Skip" was pressed.
    func dismissLauncher() { launcher?.onChoose?(nil) }
}

/// Minimal launcher: recent workspaces, Open Folder…, Skip.
final class LauncherSheet: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let window: NSWindow
    private let recents: [Workspace]
    private let table = NSTableView()
    var onChoose: ((String?) -> Void)?
    var onOpenFolder: (() -> Void)?

    init(recents: [Workspace]) {
        self.recents = recents
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 340),
                          styleMask: [.titled], backing: .buffered, defer: true)
        super.init()

        let title = NSTextField(labelWithString: recents.isEmpty ? "Open a folder to start" : "Open a workspace")
        title.font = .systemFont(ofSize: 15, weight: .semibold)

        table.addTableColumn(NSTableColumn(identifier: .init("ws")))
        table.headerView = nil
        table.rowHeight = 36
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openSelected)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.isHidden = recents.isEmpty

        let open = NSButton(title: "Open", target: self, action: #selector(openSelected))
        open.keyEquivalent = "\r"
        open.isEnabled = !recents.isEmpty
        let folder = NSButton(title: "Open Folder…", target: self, action: #selector(openFolder))
        let skip = NSButton(title: "Skip", target: self, action: #selector(skip))
        skip.keyEquivalent = "\u{1b}"

        let buttons = NSStackView(views: [skip, NSView(), folder, open])
        buttons.distribution = .fill
        let stack = NSStackView(views: [title, scroll, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
        ])
        window.contentView = content
        if !recents.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
    }

    @objc private func openSelected() {
        let r = table.selectedRow
        guard r >= 0, r < recents.count else { return }
        onChoose?(recents[r].root)
    }

    @objc private func openFolder() { onOpenFolder?() }
    @objc private func skip() { onChoose?(nil) }

    func numberOfRows(in tableView: NSTableView) -> Int { recents.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let ws = recents[row]
        let s = NSMutableAttributedString(string: ws.name + "\n", attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)])
        s.append(NSAttributedString(string: (ws.root as NSString).abbreviatingWithTildeInPath,
                                    attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
        let f = NSTextField(labelWithAttributedString: s)
        f.lineBreakMode = .byTruncatingMiddle
        return f
    }
}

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

    static let templatesMenuTitle = "New Workspace from Template"

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu.title == Self.templatesMenuTitle { return buildTemplatesMenu(menu) }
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

    // MARK: Templates

    func templates() -> [Template] { store.loadTemplates() }

    /// Save the on-screen layout (with running commands) as a reusable template.
    @discardableResult
    func saveTemplate(named name: String) -> Template? {
        guard let root = currentRoot, let layout = main?.tiles.snapshotLayout(captureRunningCommands: true) else { return nil }
        let t = Template.make(name: name, from: layout, root: root)
        do { try store.saveTemplate(t); return t }
        catch { NSLog("Manager: could not save template: \(error)"); return nil }
    }

    /// File ▸ Save Layout as Template…: ask for a name (defaults to the folder's name).
    @objc func saveLayoutAsTemplate(_ sender: Any?) {
        guard let window = main?.view.window else { return }
        let alert = NSAlert()
        alert.messageText = "Save Layout as Template"
        alert.informativeText = "Tiles, folders (relative to the workspace) and running commands are saved. Commands re-run when the template is used."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = currentRoot.map { ($0 as NSString).lastPathComponent } ?? "Template"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            let name = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard response == .alertFirstButtonReturn, !name.isEmpty else { return }
            self?.saveTemplate(named: name)
        }
        alert.window.initialFirstResponder = field
    }

    @objc func revealTemplates(_ sender: Any?) {
        let dir = store.url("templates")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([dir])
    }

    private func buildTemplatesMenu(_ menu: NSMenu) {
        let ts = templates()
        for t in ts {
            let item = NSMenuItem(title: t.name, action: #selector(newFromTemplate(_:)), keyEquivalent: "")
            item.representedObject = t.name
            item.target = self
            menu.addItem(item)
        }
        if ts.isEmpty { menu.addItem(NSMenuItem(title: "No Templates Yet", action: nil, keyEquivalent: "")) }
        menu.addItem(.separator())
        let reveal = NSMenuItem(title: "Show Templates Folder", action: #selector(revealTemplates(_:)), keyEquivalent: "")
        reveal.target = self
        menu.addItem(reveal)
    }

    /// Pick a folder, then lay it out from the template.
    @objc private func newFromTemplate(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String,
              let t = templates().first(where: { $0.name == name }) else { return }
        main?.chooseFolder { [weak self] root in
            guard let root else { return }
            self?.open(root, layout: t.instantiate(root: root))
        }
    }

    // MARK: Launcher

    private var launcher: LauncherSheet?

    /// Shown at launch: pick a recent workspace or a folder. No shell starts until a choice is made.
    func showLauncher(over window: NSWindow) {
        let ts = templates()
        let sheet = LauncherSheet(recents: list.items, templates: ts.map(\.name))
        let layoutFor: (String, String?) -> SavedLayout? = { root, name in
            name.flatMap { n in ts.first { $0.name == n } }?.instantiate(root: root)
        }
        sheet.onChoose = { [weak self, weak window] root, template in
            guard let self, let window else { return }
            if let sheetWindow = self.launcher?.window { window.endSheet(sheetWindow) }
            self.launcher = nil
            let root = root ?? NSHomeDirectory()
            self.open(root, layout: layoutFor(root, template))
        }
        sheet.onOpenFolder = { [weak self, weak window] template in
            guard let self, let window else { return }
            if let sheetWindow = self.launcher?.window { window.endSheet(sheetWindow) }
            self.launcher = nil
            self.main?.chooseFolder { root in
                let root = root ?? NSHomeDirectory()
                self.open(root, layout: layoutFor(root, template))
            }
        }
        launcher = sheet
        window.beginSheet(sheet.window)
    }

    var isLauncherVisible: Bool { launcher != nil }

    /// For tests: dismiss as if "Skip" was pressed.
    func dismissLauncher() { launcher?.onChoose?(nil, nil) }
}

/// Minimal launcher: recent workspaces, an optional template, Open Folder…, Skip.
final class LauncherSheet: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let window: NSWindow
    private let recents: [Workspace]
    private let table = NSTableView()
    private let templatePopup = NSPopUpButton()
    /// (folder or nil for Skip, chosen template name)
    var onChoose: ((String?, String?) -> Void)?
    var onOpenFolder: ((String?) -> Void)?

    init(recents: [Workspace], templates: [String] = []) {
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

        templatePopup.addItem(withTitle: "Saved layout")
        templatePopup.addItems(withTitles: templates.map { "Template: \($0)" })
        templatePopup.isHidden = templates.isEmpty
        templatePopup.toolTip = "Lay out the folder from a template instead of its saved layout"

        let buttons = NSStackView(views: [skip, NSView(), templatePopup, folder, open])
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

    /// nil = use the folder's saved layout.
    private var chosenTemplate: String? {
        let i = templatePopup.indexOfSelectedItem
        guard i > 0, let title = templatePopup.titleOfSelectedItem else { return nil }
        return String(title.dropFirst("Template: ".count))
    }

    @objc private func openSelected() {
        let r = table.selectedRow
        guard r >= 0, r < recents.count else { return }
        onChoose?(recents[r].root, chosenTemplate)
    }

    @objc private func openFolder() { onOpenFolder?(chosenTemplate) }
    @objc private func skip() { onChoose?(nil, nil) }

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

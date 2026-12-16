import AppKit

/// Top-left toolbar button naming the session folder. Its menu re-roots this window:
/// the explorer, new terminals and git tracking move; running terminals and the layout stay.
///
///     [▾ manager]
///     Choose Folder…
///     ENCLOSING FOLDERS  personal, code, ~, …
///     RECENT             other workspaces
@MainActor
final class RootPicker: NSObject, NSMenuDelegate {
    let popup = NSPopUpButton(frame: .zero, pullsDown: true)

    /// Re-root to a folder (set by the app delegate).
    var onChoose: ((String) -> Void)?
    /// Show the folder picker, then re-root (set by the app delegate).
    var onChooseFolder: (() -> Void)?
    /// Recent workspace folders, most recent first (set by the app delegate).
    var recentRoots: () -> [String] = { [] }

    private(set) var root: String = NSHomeDirectory()
    private static let chooseTag = 1
    private static let folderTag = 2

    override init() {
        super.init()
        popup.controlSize = .regular
        popup.font = .systemFont(ofSize: 13, weight: .semibold)
        popup.target = self
        popup.action = #selector(choose(_:))
        popup.menu?.delegate = self
        show(root: root)
    }

    /// Reflect the window's session folder.
    func show(root: String) {
        self.root = root
        // A pull-down shows its first item as the button's title.
        rebuild(popup.menu ?? NSMenu())
        popup.toolTip = (root as NSString).abbreviatingWithTildeInPath
            + "\nChange the folder for this window. Running terminals stay where they are."
    }

    func menuNeedsUpdate(_ menu: NSMenu) { rebuild(menu) }

    private func rebuild(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        let title = NSMenuItem(title: Self.displayName(root), action: nil, keyEquivalent: "")
        title.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        menu.addItem(title)
        let choose = NSMenuItem(title: "Choose Folder…", action: nil, keyEquivalent: "")
        choose.tag = Self.chooseTag
        menu.addItem(choose)

        let ancestors = Self.ancestors(of: root)
        if !ancestors.isEmpty {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: "Enclosing Folders"))
            for path in ancestors { menu.addItem(folderItem(path)) }
        }
        let recents = recentRoots().filter { $0 != root && !ancestors.contains($0) }
        if !recents.isEmpty {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: "Recent"))
            for path in recents { menu.addItem(folderItem(path)) }
        }
    }

    private func folderItem(_ path: String) -> NSMenuItem {
        let item = NSMenuItem(title: Self.displayName(path), action: nil, keyEquivalent: "")
        item.tag = Self.folderTag
        item.representedObject = path
        item.toolTip = (path as NSString).abbreviatingWithTildeInPath
        return item
    }

    @objc private func choose(_ sender: Any?) {
        guard let item = popup.selectedItem else { return }
        switch item.tag {
        case Self.chooseTag: onChooseFolder?()
        case Self.folderTag: (item.representedObject as? String).map { onChoose?($0) }
        default: break
        }
    }

    // MARK: Pure helpers (self-tested)

    static func displayName(_ path: String) -> String {
        path == NSHomeDirectory() ? "~" : path == "/" ? "/" : (path as NSString).lastPathComponent
    }

    /// Enclosing folders from the nearest up to "/".
    static func ancestors(of path: String) -> [String] {
        var out: [String] = []
        var p = (path as NSString).standardizingPath
        while p != "/" {
            p = (p as NSString).deletingLastPathComponent
            out.append(p)
        }
        return out
    }

    /// Items that re-root to a folder, in menu order (for tests).
    var folderChoices: [String] {
        rebuild(popup.menu ?? NSMenu())
        return popup.itemArray.filter { $0.tag == Self.folderTag }.compactMap { $0.representedObject as? String }
    }

    /// Choose the folder item for `path` as a click would (for tests).
    func simulateChoose(_ path: String) {
        rebuild(popup.menu ?? NSMenu())
        guard let i = popup.itemArray.firstIndex(where: { $0.representedObject as? String == path }) else { return }
        popup.selectItem(at: i)
        popup.sendAction(popup.action, to: popup.target)
    }
}

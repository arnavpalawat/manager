import AppKit
import ManagerKit

/// Programmatic main menu (no nib). Every rebindable command is a menu item tagged with
/// its `ShortcutAction`, so the menu is the one registry of "action → selector + target".
/// Key equivalents are display-only: `KeyDispatcher` is the single key path, and the
/// menus' delegate stops AppKit from matching equivalents a second time.
@MainActor
final class MainMenu {
    let menu = NSMenu()
    private(set) var items: [ShortcutAction: NSMenuItem] = [:]

    init(main mainSplit: MainSplitViewController, router: EditRouter, delegate: NSMenuDelegate) {
        let tiles = mainSplit.tiles

        let appMenu = submenu("Manager", delegate)
        // Target nil: AppDelegate answers through the responder chain as NSApp's delegate.
        add(.openShortcuts, #selector(AppDelegate.showShortcuts(_:)), nil, to: appMenu)
        appMenu.addItem(.separator())
        add(.hide, #selector(NSApplication.hide(_:)), NSApp, to: appMenu)
        appMenu.addItem(.separator())
        add(.quit, #selector(NSApplication.terminate(_:)), NSApp, to: appMenu)

        let fileMenu = submenu("File", delegate)
        add(.newTab, #selector(TilesViewController.newTab(_:)), tiles, to: fileMenu)
        add(.closeTab, #selector(TilesViewController.closeTab(_:)), tiles, to: fileMenu)
        fileMenu.addItem(.separator())
        add(.openFolder, #selector(MainSplitViewController.openFolder(_:)), mainSplit, to: fileMenu)
        fileMenu.addItem(.separator())
        // Targets the editor directly, so ⌘S saves the open file even while a terminal has focus.
        add(.save, #selector(CodeViewerViewController.saveDocument(_:)), mainSplit.explorer.viewer, to: fileMenu)

        let editMenu = submenu("Edit", delegate)
        add(.undo, #selector(EditRouter.undo(_:)), router, to: editMenu)
        add(.redo, #selector(EditRouter.redo(_:)), router, to: editMenu)
        editMenu.addItem(.separator())
        add(.cut, #selector(EditRouter.cut(_:)), router, to: editMenu)
        add(.copy, #selector(EditRouter.copy(_:)), router, to: editMenu)
        add(.paste, #selector(EditRouter.paste(_:)), router, to: editMenu)
        add(.selectAll, #selector(EditRouter.selectAll(_:)), router, to: editMenu)

        let termMenu = submenu("Terminal", delegate)
        add(.lineStart, #selector(EditRouter.lineStart(_:)), router, to: termMenu)
        add(.lineEnd, #selector(EditRouter.lineEnd(_:)), router, to: termMenu)
        add(.deleteToLineStart, #selector(EditRouter.deleteToLineStart(_:)), router, to: termMenu)

        // Pane commands target the tiles controller directly, so they work
        // regardless of which view (explorer, terminal…) holds focus.
        let paneMenu = submenu("Pane", delegate)
        add(.splitRight, #selector(TilesViewController.splitRight(_:)), tiles, to: paneMenu)
        add(.splitDown, #selector(TilesViewController.splitDown(_:)), tiles, to: paneMenu)
        paneMenu.addItem(.separator())
        add(.closePane, #selector(TilesViewController.closePane(_:)), tiles, to: paneMenu)
        paneMenu.addItem(.separator())
        // Tags encode the direction: 0 left, 1 right, 2 up, 3 down.
        for (tag, a) in [ShortcutAction.focusLeft, .focusRight, .focusUp, .focusDown].enumerated() {
            add(a, #selector(TilesViewController.focusNeighborAction(_:)), tiles, to: paneMenu).tag = tag
        }
        paneMenu.addItem(.separator())
        for (tag, a) in [ShortcutAction.moveLeft, .moveRight, .moveUp, .moveDown].enumerated() {
            add(a, #selector(TilesViewController.swapWithNeighborAction(_:)), tiles, to: paneMenu).tag = tag
        }
        paneMenu.addItem(.separator())
        for n in 1...9 {
            add(.focusPane(n)!, #selector(TilesViewController.focusPaneNumber(_:)), tiles, to: paneMenu).tag = n
        }

        let viewMenu = submenu("View", delegate)
        add(.nextTab, #selector(TilesViewController.selectNextTab(_:)), tiles, to: viewMenu)
        add(.previousTab, #selector(TilesViewController.selectPreviousTab(_:)), tiles, to: viewMenu)
        viewMenu.addItem(.separator())
        add(.toggleExplorer, #selector(MainSplitViewController.toggleExplorer(_:)), mainSplit, to: viewMenu)
        add(.goToFile, #selector(ExplorerViewController.showQuickOpen(_:)), mainSplit.explorer, to: viewMenu)
        add(.toggleGitTile, #selector(TilesViewController.toggleGitTile(_:)), tiles, to: viewMenu)
        add(.pinGitTile, #selector(TilesViewController.togglePinGitTile(_:)), tiles, to: viewMenu)
        add(.newChangesTile, #selector(TilesViewController.newChangesPane(_:)), tiles, to: viewMenu)
        add(.toggleDashboard, #selector(TilesViewController.toggleDashboard(_:)), tiles, to: viewMenu)

        let windowMenu = submenu("Window", delegate)
        add(.minimize, #selector(NSWindow.miniaturize(_:)), nil, to: windowMenu)
        NSApp.windowsMenu = windowMenu
    }

    private func submenu(_ title: String, _ delegate: NSMenuDelegate) -> NSMenu {
        let m = NSMenu(title: title)
        m.delegate = delegate
        let holder = NSMenuItem()
        holder.submenu = m
        menu.addItem(holder)
        return m
    }

    @discardableResult
    private func add(_ action: ShortcutAction, _ sel: Selector, _ target: AnyObject?, to m: NSMenu) -> NSMenuItem {
        let i = NSMenuItem(title: action.title, action: sel, keyEquivalent: "")
        i.target = target
        m.addItem(i)
        items[action] = i
        return i
    }

    /// Show each item's current binding.
    func apply(_ keymap: Keymap) {
        for (action, item) in items {
            if let eq = keymap.chord(for: action)?.menuEquivalent {
                item.keyEquivalent = eq.key
                item.keyEquivalentModifierMask = eq.mask
            } else {
                item.keyEquivalent = ""
                item.keyEquivalentModifierMask = []
            }
        }
    }

    /// Run an action through its menu item (same target, selector and sender as a click).
    /// Returns false when the item is missing or (if `validate`) disabled.
    @discardableResult
    func perform(_ action: ShortcutAction, validate: Bool = true) -> Bool {
        guard let item = items[action], let sel = item.action else { return false }
        if validate {
            item.menu?.update() // run validation so a disabled item doesn't fire
            guard item.isEnabled else { return false }
        }
        return NSApp.sendAction(sel, to: item.target, from: item)
    }
}

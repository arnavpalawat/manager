import AppKit

/// Programmatic main menu (no nib). Actions travel the responder chain.
enum MainMenu {
    static func build(tiles: TilesViewController) -> NSMenu {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Hide Manager", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Manager", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        // Pane commands target the tiles controller directly, so they work
        // regardless of which view (explorer, terminal…) holds focus.
        let paneItem = NSMenuItem()
        let paneMenu = NSMenu(title: "Pane")
        paneMenu.addItem(item("Split Right", #selector(TilesViewController.splitRight(_:)), "d", [.command], tiles))
        paneMenu.addItem(item("Split Down", #selector(TilesViewController.splitDown(_:)), "d", [.command, .shift], tiles))
        paneMenu.addItem(.separator())
        paneMenu.addItem(item("Close Pane", #selector(TilesViewController.closePane(_:)), "w", [.command], tiles))
        paneItem.submenu = paneMenu
        main.addItem(paneItem)

        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(withTitle: "Toggle Explorer", action: #selector(MainSplitViewController.toggleExplorer(_:)), keyEquivalent: "b")
        viewItem.submenu = viewMenu
        main.addItem(viewItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu

        return main
    }

    static func item(_ title: String, _ action: Selector, _ key: String,
                     _ mods: NSEvent.ModifierFlags, _ target: AnyObject) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = mods
        i.target = target
        return i
    }
}

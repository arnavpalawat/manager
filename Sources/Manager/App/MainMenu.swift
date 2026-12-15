import AppKit

/// Programmatic main menu (no nib). Actions travel the responder chain.
enum MainMenu {
    static func build(main mainSplit: MainSplitViewController) -> NSMenu {
        let tiles = mainSplit.tiles
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Hide Manager", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Manager", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(item("Open Folder…", #selector(MainSplitViewController.openFolder(_:)), "o", [.command], mainSplit))
        fileMenu.addItem(.separator())
        // Targets the editor directly, so ⌘S saves the open file even while a terminal has focus.
        fileMenu.addItem(item("Save", #selector(CodeViewerViewController.saveDocument(_:)), "s", [.command],
                              mainSplit.explorer.viewer))
        fileItem.submenu = fileMenu
        main.addItem(fileItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(item("Redo", Selector(("redo:")), "z", [.command, .shift]))
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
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
        paneMenu.addItem(.separator())
        let arrows: [(String, Int)] = [
            (String(UnicodeScalar(NSLeftArrowFunctionKey)!), 0), (String(UnicodeScalar(NSRightArrowFunctionKey)!), 1),
            (String(UnicodeScalar(NSUpArrowFunctionKey)!), 2), (String(UnicodeScalar(NSDownArrowFunctionKey)!), 3),
        ]
        let names = ["Left", "Right", "Up", "Down"]
        for (key, tag) in arrows {
            let i = item("Focus \(names[tag])", #selector(TilesViewController.focusNeighborAction(_:)), key, [.command, .option], tiles)
            i.tag = tag
            paneMenu.addItem(i)
        }
        paneMenu.addItem(.separator())
        for (key, tag) in arrows {
            let i = item("Move \(names[tag])", #selector(TilesViewController.swapWithNeighborAction(_:)), key, [.command, .shift], tiles)
            i.tag = tag
            paneMenu.addItem(i)
        }
        paneMenu.addItem(.separator())
        for n in 1...9 {
            let i = item("Focus Pane \(n)", #selector(TilesViewController.focusPaneNumber(_:)), "\(n)", [.command], tiles)
            i.tag = n
            paneMenu.addItem(i)
        }
        paneItem.submenu = paneMenu
        main.addItem(paneItem)

        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(item("Toggle Explorer", #selector(MainSplitViewController.toggleExplorer(_:)), "b", [.command], mainSplit))
        viewMenu.addItem(item("Go to File…", #selector(ExplorerViewController.showQuickOpen(_:)), "p", [.command], mainSplit.explorer))
        viewMenu.addItem(item("Toggle Git Tile", #selector(TilesViewController.toggleGitTile(_:)), "g", [.command], tiles))
        viewMenu.addItem(item("Pin Git Tile to Current Repo", #selector(TilesViewController.togglePinGitTile(_:)), "g", [.command, .option], tiles))
        viewMenu.addItem(item("New Changes Tile", #selector(TilesViewController.newChangesPane(_:)), "g", [.command, .shift], tiles))
        viewMenu.addItem(item("Toggle Dashboard", #selector(TilesViewController.toggleDashboard(_:)), "o", [.command, .shift], tiles))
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
                     _ mods: NSEvent.ModifierFlags, _ target: AnyObject? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = mods
        i.target = target
        return i
    }
}

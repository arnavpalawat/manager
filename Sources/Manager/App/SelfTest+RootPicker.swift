import AppKit

/// The top-left folder picker re-roots this window only: explorer and new terminals move,
/// running terminals and the layout stay.
extension SelfTest {
    static func rootPickerChecks(_ main: MainSplitViewController) async {
        let item = main.view.window?.toolbar?.items.first { $0.itemIdentifier == MainToolbar.rootItem }
        guard let popup = item?.view as? NSPopUpButton, let picker = popup.target as? RootPicker else {
            return check("toolbar has the folder picker", false)
        }
        check("folder picker replaces the window title", main.view.window?.titleVisibility == .hidden)
        check("ancestors run from the nearest folder up to /", RootPicker.ancestors(of: "/a/b/c") == ["/a/b", "/a", "/"])

        let original = main.tiles.sessionRoot
        defer { main.setSessionRoot(original) }
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("manager-root-\(getpid())")
        let child = (base as NSString).appendingPathComponent("child")
        try? FileManager.default.createDirectory(atPath: child, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: base) }

        main.setSessionRoot(child)
        check("folder picker names the session folder", popup.itemArray.first?.title == "child")
        check("folder picker offers the enclosing folder", picker.folderChoices.first == base)

        let panes = Set(main.tiles.panes.keys)
        picker.simulateChoose(base)
        check("choosing a folder re-roots new terminals", main.tiles.sessionRoot == base)
        check("choosing a folder re-roots the explorer", main.explorer.tree.rootPath == base)
        check("choosing a folder keeps running terminals", Set(main.tiles.panes.keys) == panes)
        check("folder picker follows the new root", popup.itemArray.first?.title == "manager-root-\(getpid())")
    }
}

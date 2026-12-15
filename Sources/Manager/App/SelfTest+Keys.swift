import AppKit
import ManagerKit

/// Keyboard dispatcher checks with synthetic key events against the live window.
extension SelfTest {
    static func keyEvent(_ keyCode: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags,
                         window: NSWindow?) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                         windowNumber: window?.windowNumber ?? 0, context: nil,
                         characters: chars, charactersIgnoringModifiers: chars,
                         isARepeat: false, keyCode: keyCode)!
    }

    static let kRight: UInt16 = 124, kLeft: UInt16 = 123, kDelete: UInt16 = 51

    static func keyChecks(_ tiles: TilesViewController, _ keys: KeyDispatcher) async {
        let w = tiles.view.window
        guard let leaves = tiles.tree?.leaves, leaves.count == 2 else {
            return check("keys: expected two panes", false)
        }
        tiles.focus(leaves[0])
        await step(0.2)
        check("keys: terminal has keyboard focus", EditRouter.focusedTerminal(in: w)?.paneID == leaves[0])

        let optRight = keyEvent(kRight, "\u{F703}", [.option, .function, .numericPad], window: w)
        check("keys: ⌥→ resolves to Focus Right", keys.resolve(optRight) == .focusRight)
        check("keys: plain → passes through", keys.resolve(keyEvent(kRight, "\u{F703}", [.function, .numericPad], window: w)) == nil)
        check("keys: plain ⌫ passes through", keys.resolve(keyEvent(kDelete, "\u{7f}", [], window: w)) == nil)
        check("keys: ⌘← resolves to line start", keys.resolve(keyEvent(kLeft, "\u{F702}", [.command, .function, .numericPad], window: w)) == .lineStart)
        check("keys: ⌘A resolves to Select All", keys.resolve(keyEvent(0, "a", [.command], window: w)) == .selectAll)
        check("keys: ⌘⇧D resolves via unshifted char", keys.resolve(keyEvent(2, "D", [.command, .shift], window: w)) == .splitDown)

        // A real dispatch: ⌥→ moves focus between side-by-side panes.
        let side = isSideBySide(tiles, leaves[0], leaves[1])
        let ev = side ? optRight : keyEvent(125, "\u{F701}", [.option, .function, .numericPad], window: w)
        check("keys: ⌥-arrow dispatch moves pane focus", keys.handle(ev) && tiles.focused == leaves[1])

        // Keys the dispatcher consumes but that still type into the terminal (here ⌘← → ^A)
        // must still reach the model picker's typing tracker (another local monitor), so a
        // queued model switch never types over them.
        tiles.focus(leaves[0])
        if let pane = tiles.panes[leaves[0]] as? TermPane, let model = pane.model {
            let before = model.lastUserInput
            NSApp.sendEvent(keyEvent(kLeft, "\u{F702}", [.command, .function, .numericPad], window: w))
            check("keys: consumed terminal keys still count as typing for the model picker",
                  model.lastUserInput > before)
        } else {
            print("SKIP  keys: model picker not attached to this terminal")
        }

        keys.isSuspended = true
        check("keys: suspended dispatcher passes everything", keys.resolve(optRight) == nil)
        keys.isSuspended = false
        tiles.focus(leaves[0])
    }
}

extension SelfTest {
    /// Save / Undo / Redo through the real key path (dispatcher → menu → target), including the
    /// cross-focus cases: ⌘S from a terminal saves the editor, ⌘Z in a terminal leaves it alone.
    static func editorKeyChecks(_ viewer: CodeViewerViewController, _ tiles: TilesViewController,
                                _ keys: KeyDispatcher) async {
        let w = tiles.view.window
        let fm = FileManager.default
        let dir = NSTemporaryDirectory() + "selftest-editorkeys-\(getpid())"
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: dir) }
        let path = dir + "/.env.local"
        fm.createFile(atPath: path, contents: Data("A=1\n".utf8), attributes: [.posixPermissions: 0o600])
        let cmdZ = keyEvent(6, "z", [.command], window: w)
        let cmdShiftZ = keyEvent(6, "Z", [.command, .shift], window: w)
        let cmdS = keyEvent(1, "s", [.command], window: w)

        viewer.open(path)
        await viewer.settled() // files load off the main thread
        viewer.typeForTesting("B=2\n") // the editor now has focus
        check("editor keys: ⌘Z resolves to Undo", keys.resolve(cmdZ) == .undo)
        check("editor keys: ⌘Z undoes the typed edit",
              keys.handle(cmdZ) && viewer.displayedText == "A=1\n" && !viewer.hasUnsavedChanges)
        check("editor keys: ⇧⌘Z redoes it", keys.handle(cmdShiftZ) && viewer.displayedText == "A=1\nB=2\n")

        guard let term = tiles.tree?.leaves.first(where: { tiles.panes[$0] is TermPane }) else {
            return check("editor keys: a terminal to focus", false)
        }
        tiles.focus(term)
        check("editor keys: terminal has focus", EditRouter.focusedTerminal(in: w) != nil)
        check("editor keys: ⌘Z in a terminal is consumed and leaves the editor alone",
              keys.handle(cmdZ) && viewer.displayedText == "A=1\nB=2\n" && viewer.hasUnsavedChanges)
        check("editor keys: ⌘S from a terminal saves the editor",
              keys.handle(cmdS) && !viewer.hasUnsavedChanges && fm.contents(atPath: path) == Data("A=1\nB=2\n".utf8))
    }
}

extension SelfTest {
    /// Tabs: create, switch, background shells survive, emptied tabs disappear.
    static func tabChecks(_ tiles: TilesViewController, _ keys: KeyDispatcher) async {
        let w = tiles.view.window
        let shells = childCount()
        let firstTabPanes = tiles.tree?.leaves ?? []
        let firstFocus = tiles.focused
        check("tabs: ⌘T resolves to New Tab", keys.resolve(keyEvent(17, "t", [.command], window: w)) == .newTab)

        tiles.newTab(nil)
        await step(0.8)
        check("tabs: new tab is active", tiles.tabs.count == 2 && tiles.tabs.activeIndex == 1)
        check("tabs: new tab has one terminal", tiles.tree?.leaves.count == 1)
        check("tabs: one more shell", childCount() == shells + 1)
        check("tabs: tab bar shows with two tabs", !tiles.tabBar.isHidden && tiles.tabBar.titles.count == 2)
        check("tabs: first tab's panes detached", firstTabPanes.allSatisfy { tiles.panes[$0]?.superview == nil })

        tiles.splitRight(nil)
        await step(0.5)
        check("tabs: split inside new tab", tiles.tree?.leaves.count == 2 && framesValid(tiles))

        tiles.selectPreviousTab(nil)
        await step(0.2)
        check("tabs: previous tab restores its layout", tiles.tree?.leaves == firstTabPanes)
        check("tabs: previous tab restores its focus", tiles.focused == firstFocus)
        check("tabs: background tab shells keep running", childCount() == shells + 2)
        check("tabs: frames valid after switching", framesValid(tiles))

        tiles.selectNextTab(nil)
        tiles.closePane(nil)
        tiles.closePane(nil)
        await step(0.8)
        check("tabs: closing a tab's last pane removes the tab", tiles.tabs.count == 1)
        check("tabs: lands back on the first tab", tiles.tree?.leaves == firstTabPanes && tiles.focused == firstFocus)
        let gone = await until(5) { childCount() == shells }
        if !gone {
            let all = ProcessRunner.run("/bin/ps", ["-A", "-o", "pid,ppid,stat,etime,comm"], cwd: "/")?.text ?? ""
            print("DIAG children=\(childCount()) expected=\(shells)")
            print(all.split(separator: "\n").filter { $0.split(separator: " ").dropFirst().first == "\(getpid())" }.joined(separator: "\n"))
        }
        check("tabs: their shells are gone", gone)
        check("tabs: tab bar hides with one tab", tiles.tabBar.isHidden)

        tiles.newTab(nil)
        await step(0.5)
        tiles.closeTab(nil)
        await step(0.8)
        check("tabs: ⇧⌘W closes the tab and its shells", await until(5) { tiles.tabs.count == 1 && childCount() == shells })
    }
}

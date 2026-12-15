import AppKit
import CoreGraphics
import ManagerKit

/// Keyboard Shortcuts window: recording, validation, conflicts, reset, closing.
/// Must run with `MANAGER_KEYBINDINGS` pointing at a throwaway file (it writes bindings).
extension SelfTest {
    static func shortcutsChecks(_ mainWindow: NSWindow?, _ keys: KeyDispatcher) async {
        // These checks save through the store: never let them reach the user's real file.
        let realFile = AppSupport.directory.appendingPathComponent("keybindings.json").standardizedFileURL
        guard KeymapStore.shared.fileURL.standardizedFileURL != realFile else {
            return check("shortcuts: keybindings store is isolated from the user's file", false)
        }
        guard let app = NSApp.delegate as? AppDelegate else {
            return check("shortcuts: app delegate available", false)
        }
        let store = KeymapStore.shared
        check("shortcuts: starts from default keymap", store.keymap == Keymap())

        // Open through the real menu path (⌘, is an app-category action, so it resolves anywhere).
        let cmdComma = keyEvent(43, ",", [.command], window: mainWindow)
        check("shortcuts: ⌘, resolves to Keyboard Shortcuts", keys.resolve(cmdComma) == .openShortcuts)
        check("shortcuts: ⌘, opens the window", keys.handle(cmdComma))
        await step(0.4)
        guard let ctl = app.shortcuts, let win = ctl.window else {
            return check("shortcuts: window controller exists", false)
        }
        check("shortcuts: window visible and titled", win.isVisible && win.title == "Keyboard Shortcuts")
        let groups = ctl.rows.filter { if case .group = $0 { return true }; return false }.count
        check("shortcuts: one group per category plus every action",
              groups == ShortcutAction.Category.allCases.count
                  && ctl.tableView.numberOfRows == ShortcutAction.allCases.count + groups)
        check("shortcuts: row shows current chord",
              ctl.recorderCell(for: .splitDown, makeIfNecessary: true)?.button.title == "⇧⌘D")

        // Record ⌃⌘E for Toggle Explorer.
        ctl.startRecording(.toggleExplorer)
        check("shortcuts: recording suspends the dispatcher", keys.isSuspended && ctl.isRecording)
        check("shortcuts: recorder shows prompt",
              ctl.recorderCell(for: .toggleExplorer, makeIfNecessary: true)?.button.title == ShortcutRecorderCell.recordingTitle)
        if let flags = flagsChangedEvent() {
            check("shortcuts: bare modifier press is ignored",
                  !ctl.handleRecorderEvent(flags) && ctl.recording == .toggleExplorer)
        } else {
            check("shortcuts: could build a flagsChanged event", false)
        }
        let ctrlCmdE = keyEvent(14, "e", [.command, .control], window: win)
        check("shortcuts: recorder consumes the chord", ctl.handleRecorderEvent(ctrlCmdE))
        await step(0.1)
        let ctrlCmdEChord = KeyChord(.char("e"), [.ctrl, .cmd])
        check("shortcuts: store keymap updated", store.keymap.chord(for: .toggleExplorer) == ctrlCmdEChord)
        check("shortcuts: recording ended, dispatcher resumed", !ctl.isRecording && !keys.isSuspended)
        check("shortcuts: dispatcher resolves new chord",
              keys.resolve(keyEvent(14, "e", [.command, .control], window: mainWindow)) == .toggleExplorer)
        check("shortcuts: old chord ⌘B no longer resolves",
              keys.resolve(keyEvent(11, "b", [.command], window: mainWindow)) == nil)
        check("shortcuts: Reset enabled once customized",
              ctl.resetCell(for: .toggleExplorer, makeIfNecessary: true)?.button.isEnabled == true
                  && ctl.resetCell(for: .splitDown, makeIfNecessary: true)?.button.isEnabled == false)
        check("shortcuts: cell shows the new chord",
              ctl.recorderCell(for: .toggleExplorer, makeIfNecessary: true)?.button.title == "⌃⌘E")

        // Esc cancels without changing anything.
        let before = store.keymap
        ctl.startRecording(.goToFile)
        check("shortcuts: Esc cancels recording",
              ctl.handleRecorderEvent(keyEvent(53, "\u{1b}", [], window: win)) && !ctl.isRecording
                  && store.keymap == before && !keys.isSuspended)

        // Conflict: ⌘T for Split Right collides with New Tab.
        ctl.startRecording(.splitRight)
        ctl.handleRecorderEvent(keyEvent(17, "t", [.command], window: win))
        check("shortcuts: ⌘T for Split Right reports New Tab conflict",
              ctl.pendingConflict?.others == [.newTab] && ctl.message == "⌘T is used by New Tab")
        check("shortcuts: conflict leaves bindings untouched until confirmed", store.keymap == before)
        ctl.replacePending(nil)
        await step(0.1)
        check("shortcuts: Replace binds Split Right to ⌘T",
              store.keymap.chord(for: .splitRight) == KeyChord(.char("t"), [.cmd]))
        check("shortcuts: Replace leaves New Tab unbound", store.keymap.chord(for: .newTab) == nil)
        check("shortcuts: dispatcher resolves ⌘T to Split Right",
              keys.resolve(keyEvent(17, "t", [.command], window: mainWindow)) == .splitRight)
        check("shortcuts: prompt dismissed after Replace", ctl.pendingConflict == nil && ctl.message.isEmpty)

        // Conflict + Cancel keeps both.
        let beforeCancel = store.keymap
        ctl.startRecording(.splitRight)
        ctl.handleRecorderEvent(keyEvent(2, "D", [.command, .shift], window: win))
        check("shortcuts: ⇧⌘D reports Split Down conflict", ctl.message == "⇧⌘D is used by Split Down")
        ctl.cancelPending(nil)
        check("shortcuts: Cancel keeps bindings", store.keymap == beforeCancel && ctl.pendingConflict == nil)

        // Text-typing chords are rejected inline.
        ctl.startRecording(.goToFile)
        ctl.handleRecorderEvent(keyEvent(14, "´", [.option], window: win))
        check("shortcuts: ⌥E rejected as typing text",
              ctl.message == "⌥E types text — add ⌘ or ⌃" && store.keymap == beforeCancel)

        // Clear unbinds.
        ctl.clearClicked(.goToFile)
        await step(0.1)
        check("shortcuts: Clear unbinds Go to File", store.keymap.chord(for: .goToFile) == nil
              && ctl.recorderCell(for: .goToFile, makeIfNecessary: true)?.button.title == ShortcutRecorderCell.unboundTitle)

        // Reset All.
        ctl.resetAll(nil)
        await step(0.1)
        check("shortcuts: Reset All restores defaults", store.keymap == Keymap())
        check("shortcuts: dispatcher back on defaults",
              keys.resolve(keyEvent(17, "t", [.command], window: mainWindow)) == .newTab)
        let saved = (try? Data(contentsOf: store.fileURL)).flatMap { try? Keymap.fromOverridesJSON($0).keymap }
        check("shortcuts: defaults persisted to the temp file", saved == Keymap())

        // ⌘W: the dispatcher ignores it in this window, so the window itself must close.
        let cmdW = keyEvent(13, "w", [.command], window: win)
        check("shortcuts: dispatcher leaves ⌘W alone in settings", keys.resolve(cmdW) == nil)
        win.makeKeyAndOrderFront(nil)
        await step(0.2)
        if NSApp.keyWindow === win {
            NSApp.sendEvent(cmdW)
            await step(0.2)
            check("shortcuts: ⌘W closes the window", !win.isVisible)
            app.showShortcuts(nil)
            await step(0.3)
            NSApp.sendEvent(keyEvent(53, "\u{1b}", [], window: win))
            await step(0.2)
            check("shortcuts: Esc closes the window when not recording", !win.isVisible)
        } else {
            // Inactive app (no key window): exercise the window's own handlers directly.
            check("shortcuts: ⌘W closes the window", win.performKeyEquivalent(with: cmdW) && !win.isVisible)
            app.showShortcuts(nil)
            await step(0.3)
            win.keyDown(with: keyEvent(53, "\u{1b}", [], window: win))
            check("shortcuts: Esc closes the window when not recording", !win.isVisible)
        }

        // Closing mid-recording restores the dispatcher.
        app.showShortcuts(nil)
        await step(0.3)
        ctl.startRecording(.newTab)
        check("shortcuts: recording again suspends", keys.isSuspended)
        win.performClose(nil)
        await step(0.2)
        check("shortcuts: closing mid-recording stops it", !win.isVisible && !ctl.isRecording)
        check("shortcuts: dispatcher not suspended after close", keys.isSuspended == false)
        check("shortcuts: keymap unchanged by aborted recording", store.keymap == Keymap())
        mainWindow?.makeKeyAndOrderFront(nil)
        await step(0.2)
    }

    /// A bare ⇧ press, as AppKit delivers it.
    private static func flagsChangedEvent() -> NSEvent? {
        guard let cg = CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: true) else { return nil }
        cg.type = .flagsChanged
        cg.flags = .maskShift
        return NSEvent(cgEvent: cg)
    }
}

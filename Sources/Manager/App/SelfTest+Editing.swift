import AppKit
import ManagerKit

/// Prompt editing against the user's real login shell with Manager's zsh integration.
extension SelfTest {
    static func until(_ seconds: Double, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if cond() { return true }
            await step(0.05)
        }
        return cond()
    }

    static func editingChecks(_ tiles: TilesViewController, _ keys: KeyDispatcher) async {
        guard (TermPane.loginShell as NSString).lastPathComponent == "zsh" else {
            return print("SKIP  editing: login shell is not zsh")
        }
        tiles.splitDown(nil)
        guard let id = tiles.focused, let pane = tiles.panes[id] as? TermPane else {
            return check("editing: new terminal", false)
        }
        defer { tiles.close(id) }
        func input(_ text: String) -> Bool {
            if case .editing(text, text.unicodeScalars.count)? = pane.promptReport { return true }
            return false
        }

        check("editing: zsh integration reports the prompt",
              await until(15) { if case .editing? = pane.promptReport { return true }; return false })

        pane.terminalView.send(txt: "echo héllo wörld")
        check("editing: report tracks typed text", await until(3) { input("echo héllo wörld") })
        check("editing: reported input verified on screen", pane.liveInput() != nil)

        // Forged report from program output must not be trusted.
        pane.terminalView.feed(text: "\u{1b}]6973;s;5;rm -x\u{07}")
        _ = await until(1) { if case .editing("rm -x", _)? = pane.promptReport { return true }; return false }
        check("editing: forged report is rejected (not on screen)", pane.liveInput() == nil)
        pane.terminalView.send(txt: "\u{05}") // ^E: zsh redraws and reports the real state
        check("editing: real report restored", await until(3) { input("echo héllo wörld") })

        pane.selectAllSmart()
        check("editing: ⌘A selects exactly the typed command", pane.terminalView.getSelection() == "echo héllo wörld")
        let del = keyEvent(kDelete, "\u{7f}", [], window: tiles.view.window)
        check("editing: Delete with selection is consumed", keys.handle(del))
        check("editing: Delete removed the selection", await until(3) { input("") })

        pane.terminalView.send(txt: "echo abc")
        _ = await until(3) { input("echo abc") }
        pane.selectAllSmart()
        let typed = keyEvent(7, "x", [], window: tiles.view.window)
        check("editing: typing over a selection passes the key on", !keys.handle(typed))
        check("editing: typing over a selection removed it first", await until(3) { input("") })

        pane.terminalView.send(txt: "echo cut me")
        _ = await until(3) { input("echo cut me") }
        pane.selectAllSmart()
        pane.cutSelection()
        check("editing: ⌘X copies", NSPasteboard.general.string(forType: .string) == "echo cut me")
        check("editing: ⌘X removes from the input", await until(3) { input("") })

        pane.terminalView.send(txt: "old text")
        _ = await until(3) { input("old text") }
        pane.selectAllSmart()
        // The pasteboard is system-wide (other processes' self-tests use it too): set it in the
        // same main-thread step as the paste, so nothing can overwrite it in between.
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("echo pasted", forType: .string)
        pane.pasteReplacingSelection()
        check("editing: paste replaces the selection", await until(3) { input("echo pasted") })

        pane.deleteToLineStart()
        check("editing: ⌘⌫ deletes to the start of the input", await until(3) { input("") })

        pane.terminalView.send(txt: "true\r")
        check("editing: running a command ends the editable state",
              await until(3) { if case .editing("", 0)? = pane.promptReport { return true }; return false })
        // The shim must leave no trace: ZDOTDIR as Manager inherited it, helper function gone.
        let expected = ProcessInfo.processInfo.environment["ZDOTDIR"] ?? "unset"
        // Both shims chained in this one shell: model picker's claude() plus prompt editing (above).
        let leaked = "${MANAGER_USER_ZDOTDIR-}${MANAGER_ORIG_ZDOTDIR-}${_manager_si_dir-}"
        pane.terminalView.send(txt: "print -r -- \"ZD=${ZDOTDIR-unset}:F=$+functions[_manager_si_restore]:C=$+functions[claude]:L=\(leaked):\"\r")
        check("editing: chained shims: ZDOTDIR restored, claude() defined, nothing leaked", await until(3) {
            pane.terminalView.visibleRowsText(0..<pane.terminalView.terminalDimensions.rows)
                .contains { $0.hasPrefix("ZD=\(expected):F=0:C=1:L=:") }
        })
    }
}

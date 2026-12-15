import AppKit
import ManagerKit

/// Target of the Edit and Terminal menus. When a terminal has keyboard focus it runs the
/// terminal behaviour; otherwise it forwards the standard AppKit action down the responder
/// chain, so text fields, the code viewer and open panels keep their native behaviour.
@MainActor
final class EditRouter: NSObject, NSMenuItemValidation {

    /// The app's main window; set by AppDelegate. Used when no window is key or main
    /// (e.g. the self-test runs without the app being active).
    static var mainWindow: (() -> NSWindow?)?

    /// The window edit commands act on.
    static var targetWindow: NSWindow? { NSApp.keyWindow ?? NSApp.mainWindow ?? mainWindow?() }

    /// The terminal pane whose terminal view is the target window's first responder.
    static var focusedTerminal: TermPane? { focusedTerminal(in: targetWindow) }

    static func focusedTerminal(in window: NSWindow?) -> TermPane? {
        guard var v = window?.firstResponder as? NSView else { return nil }
        let responder = v
        while let s = v.superview {
            if let pane = s as? TermPane { return pane.terminalView === responder ? pane : nil }
            v = s
        }
        return nil
    }

    /// First responder in the target window's chain that implements `sel`. Walked explicitly
    /// (rather than `sendAction(to: nil)`) so it works even when no window is key.
    static func chainTarget(for sel: Selector) -> NSResponder? {
        var r = targetWindow?.firstResponder
        while let x = r {
            if x.responds(to: sel) { return x }
            r = x.nextResponder
        }
        return nil
    }

    private func forward(_ sel: Selector, _ sender: Any?) {
        guard let t = Self.chainTarget(for: sel) else { return }
        NSApp.sendAction(sel, to: t, from: sender)
    }

    // MARK: Undo (terminals have none; never let ⌘Z there reach the window's shared
    // undo manager, which would silently undo an edit in the code editor)

    @objc func undo(_ sender: Any?) {
        if Self.focusedTerminal == nil { forward(Selector(("undo:")), sender) }
    }

    @objc func redo(_ sender: Any?) {
        if Self.focusedTerminal == nil { forward(Selector(("redo:")), sender) }
    }

    // MARK: Edit

    @objc func copy(_ sender: Any?) {
        if let t = Self.focusedTerminal { t.copySelection() } else { forward(#selector(NSText.copy(_:)), sender) }
    }

    @objc func cut(_ sender: Any?) {
        if let t = Self.focusedTerminal { t.cutSelection() } else { forward(#selector(NSText.cut(_:)), sender) }
    }

    @objc func paste(_ sender: Any?) {
        if let t = Self.focusedTerminal { t.pasteReplacingSelection() } else { forward(#selector(NSText.paste(_:)), sender) }
    }

    @objc func selectAll(_ sender: Any?) {
        if let t = Self.focusedTerminal { t.selectAllSmart() } else { forward(#selector(NSText.selectAll(_:)), sender) }
    }

    // MARK: Terminal line editing (falls back to the text-view equivalents elsewhere)

    @objc func lineStart(_ sender: Any?) {
        if let t = Self.focusedTerminal { t.moveToLineStart() } else { forward(#selector(NSResponder.moveToLeftEndOfLine(_:)), sender) }
    }

    @objc func lineEnd(_ sender: Any?) {
        if let t = Self.focusedTerminal { t.moveToLineEnd() } else { forward(#selector(NSResponder.moveToRightEndOfLine(_:)), sender) }
    }

    @objc func deleteToLineStart(_ sender: Any?) {
        if let t = Self.focusedTerminal { t.deleteToLineStart() } else { forward(#selector(NSResponder.deleteToBeginningOfLine(_:)), sender) }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let action = item.action else { return false }
        if let t = Self.focusedTerminal {
            switch action {
            case #selector(copy(_:)), #selector(cut(_:)): return t.terminalView.selectionActive
            case #selector(undo(_:)), #selector(redo(_:)): return false
            default: return true
            }
        }
        let standard: [Selector: Selector] = [
            #selector(copy(_:)): #selector(NSText.copy(_:)),
            #selector(cut(_:)): #selector(NSText.cut(_:)),
            #selector(paste(_:)): #selector(NSText.paste(_:)),
            #selector(selectAll(_:)): #selector(NSText.selectAll(_:)),
            #selector(undo(_:)): Selector(("undo:")),
            #selector(redo(_:)): Selector(("redo:")),
            #selector(lineStart(_:)): #selector(NSResponder.moveToLeftEndOfLine(_:)),
            #selector(lineEnd(_:)): #selector(NSResponder.moveToRightEndOfLine(_:)),
            #selector(deleteToLineStart(_:)): #selector(NSResponder.deleteToBeginningOfLine(_:)),
        ]
        guard let sel = standard[action], let target = Self.chainTarget(for: sel) else { return false }
        // Ask the real target about the standard selector, not ours.
        let probe = item.copy() as! NSMenuItem
        probe.action = sel
        if let v = target as? NSMenuItemValidation { return v.validateMenuItem(probe) }
        if let v = target as? NSUserInterfaceValidations { return v.validateUserInterfaceItem(probe) }
        return true
    }
}

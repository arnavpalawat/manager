import AppKit
import ManagerKit
import SwiftTerm

/// Text-field-like editing commands for a terminal. Full-screen programs (alternate
/// screen: vim, less, htop…) get the key's original terminal behaviour instead.
extension TermPane {
    var isAlternateScreen: Bool {
        terminalView.terminalInputStateSnapshot()?.isAlternateBuffer ?? false
    }

    func copySelection() {
        terminalView.copy(self)
    }

    func cutSelection() {
        copySelection()
    }

    func pasteReplacingSelection() {
        terminalView.paste(self)
    }

    func selectAllSmart() {
        terminalView.selectAll(self)
    }

    func moveToLineStart() {
        if isAlternateScreen { return terminalView.doCommand(by: #selector(NSResponder.moveToLeftEndOfLine(_:))) }
        terminalView.send(txt: "\u{01}") // ^A: beginning-of-line in zsh/bash emacs mode
    }

    func moveToLineEnd() {
        if isAlternateScreen { return terminalView.doCommand(by: #selector(NSResponder.moveToRightEndOfLine(_:))) }
        terminalView.send(txt: "\u{05}") // ^E
    }

    func deleteToLineStart() {
        if isAlternateScreen { return terminalView.doCommand(by: #selector(NSResponder.deleteToBeginningOfLine(_:))) }
        terminalView.send(txt: "\u{15}") // ^U
    }
}

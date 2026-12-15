import AppKit
import ManagerKit
import SwiftTerm

/// Text-field-like editing for the command being typed: ⌘A selects it, Delete / ⌘X remove
/// the selected part of it, typing or pasting replaces it.
///
/// Edits need the zsh integration (`ShellIntegration`), which reports the line editor's text
/// and cursor. That report is only trusted after `liveInput()` finds the same text on screen
/// at the cursor. Edits are sent as exact character ranges, never as simulated keystrokes.
/// Without a verified input (other shells, a running command, full-screen programs) every
/// key keeps its plain terminal behaviour.
extension TermPane {
    var isAlternateScreen: Bool {
        terminalView.terminalInputStateSnapshot()?.isAlternateBuffer ?? false
    }

    /// The command being typed, verified against the screen.
    struct LiveInput {
        let text: String
        let cursor: Int
        /// Screen cell of each input offset `0...count`, in `rows` coordinates.
        let positions: [GridPos]
        /// SwiftTerm buffer row (selection coordinates) of row 0 of the snapshot.
        let rowBase: Int
        /// Text shown before the input on its first row (the prompt's tail).
        let before: String
        var count: Int { text.unicodeScalars.count }
    }

    func liveInput() -> LiveInput? {
        guard case .editing(let text, let cursor)? = promptReport,
              let snap = terminalView.terminalContentSnapshot(region: .history(maximumScrollbackRows: 200)),
              snap.bufferKind == .normal, !snap.inputState.isAlternateBuffer,
              // `.rows(0..<1)` captures nothing past the trimmed scrollback, so its lower
              // bound is the offset between scroll-invariant rows and buffer rows.
              let trimmed = terminalView.terminalContentSnapshot(region: .rows(0..<1))?.capturedRange.lowerBound
        else { return nil }
        let first = snap.capturedRange.lowerBound
        let rows = snap.rows.map { $0.cells.map { GridCell($0.isBlank ? "" : $0.text, width: $0.width) } }
        let cursorPos = GridPos(col: snap.cursorColumn, row: snap.cursorRow - first)
        guard let positions = InputEditPlanner.positions(rows: rows, cols: snap.dimensions.cols, cursor: cursorPos,
                                                         input: text, cursorIndex: cursor) else { return nil }
        let start = positions[0]
        let before = rows[start.row].prefix(start.col).map { (c: GridCell) in c.text }.joined()
        return LiveInput(text: text, cursor: cursor, positions: positions, rowBase: first - trimmed, before: before)
    }

    // MARK: Selection ↔ input

    /// The part of the input that is selected, or nil if the selection isn't in the input.
    func selectedInputRange(_ live: LiveInput) -> Range<Int>? {
        guard terminalView.selectionActive, let sel = terminalView.getSelection(), !sel.isEmpty else { return nil }
        if let all = inputSelectAll, all.text == live.text, all.selectionText == sel {
            return 0..<live.count // made by ⌘A, so its extent is known exactly
        }
        guard let cell = mouseUpCell(live), let anchor = InputEditPlanner.offset(at: cell, in: live.positions) else {
            return nil
        }
        return InputEditPlanner.locate(sel, in: live.text, anchor: anchor, before: live.before)
    }

    /// The cell under the last mouse release, in `live` row coordinates.
    private func mouseUpCell(_ live: LiveInput) -> GridPos? {
        guard let up = TermPane.lastMouseUp, up.window === window else { return nil }
        let p = terminalView.convert(up.point, from: nil) // the terminal view is flipped
        let dims = terminalView.terminalDimensions
        guard terminalView.bounds.contains(p), dims.cols > 0, dims.rows > 0 else { return nil }
        let font = terminalView.font
        var cellW = ("W" as NSString).size(withAttributes: [.font: font]).width
        var cellH = ceil(font.ascender - font.descender + font.leading)
        // If the font estimate disagrees with the grid, fall back to an even split.
        if cellW <= 0 || Int(terminalView.bounds.width / cellW) < dims.cols { cellW = terminalView.bounds.width / CGFloat(dims.cols) }
        if cellH <= 0 || Int(terminalView.bounds.height / cellH) != dims.rows { cellH = terminalView.bounds.height / CGFloat(dims.rows) }
        let viewportTop = terminalView.terminalStateSnapshot().viewportRow
        return GridPos(col: Int(p.x / cellW), row: viewportTop + Int(p.y / cellH) - live.rowBase)
    }

    /// Delete the selected part of the input. Returns false (and does nothing) when the
    /// selection isn't verifiably inside the input.
    @discardableResult
    func deleteSelectedInput() -> Bool {
        guard let live = liveInput(), let range = selectedInputRange(live), !range.isEmpty else { return false }
        terminalView.send(txt: PromptReport.deleteCommand(range))
        terminalView.selectNone()
        inputSelectAll = nil
        return true
    }

    // MARK: Commands

    func copySelection() {
        terminalView.copy(self)
    }

    /// ⌘X: copy, then remove the selection from the input if it is there.
    /// Output text can't be removed, so cutting it only copies.
    func cutSelection() {
        guard terminalView.selectionActive else { return }
        copySelection()
        deleteSelectedInput()
    }

    func pasteReplacingSelection() {
        deleteSelectedInput()
        terminalView.paste(self)
    }

    /// ⌘A: select the command being typed; without one, select all text as before.
    func selectAllSmart() {
        inputSelectAll = nil
        guard let live = liveInput() else { return terminalView.selectAll(self) }
        guard live.count > 0 else { return terminalView.selectNone() }
        let a = live.positions[0], b = live.positions[live.count]
        terminalView.setSelectionRange(start: Position(col: a.col, row: live.rowBase + a.row),
                                       end: Position(col: b.col, row: live.rowBase + b.row))
        inputSelectAll = (live.text, terminalView.getSelection() ?? "")
    }

    func moveToLineStart() {
        if isAlternateScreen { return terminalView.doCommand(by: #selector(NSResponder.moveToLeftEndOfLine(_:))) }
        terminalView.send(txt: "\u{01}") // ^A: beginning-of-line in zsh/bash emacs mode
    }

    func moveToLineEnd() {
        if isAlternateScreen { return terminalView.doCommand(by: #selector(NSResponder.moveToRightEndOfLine(_:))) }
        terminalView.send(txt: "\u{05}") // ^E
    }

    /// ⌘⌫: delete from the start of the input to the cursor.
    func deleteToLineStart() {
        if isAlternateScreen { return terminalView.doCommand(by: #selector(NSResponder.deleteToBeginningOfLine(_:))) }
        if let live = liveInput() {
            if live.cursor > 0 { terminalView.send(txt: PromptReport.deleteCommand(0..<live.cursor)) }
            return
        }
        terminalView.send(txt: "\u{15}") // ^U (bash: to line start; plain zsh: whole line)
    }

    /// Delete / typing while text is selected. Returns true when the key was fully handled.
    func handleKeyWithSelection(_ event: NSEvent) -> Bool {
        guard terminalView.selectionActive else { return false }
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        guard mods.isEmpty else { return false }
        if event.keyCode == 51 || event.keyCode == 117 { // ⌫ / ⌦
            return deleteSelectedInput()
        }
        // Printable text replaces the selection: delete it, then let the key type as usual.
        if let chars = event.characters, !chars.isEmpty,
           chars.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7f && !(0xF700...0xF8FF).contains($0.value) }) {
            deleteSelectedInput()
        }
        return false
    }
}

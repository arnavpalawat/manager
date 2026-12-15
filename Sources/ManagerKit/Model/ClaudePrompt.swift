import Foundation

/// Reads Claude Code's on-screen prompt box to decide whether typing into it is safe.
///
/// Typing a command into the wrong screen state is dangerous: an Enter that lands on a
/// permission dialog confirms its highlighted option. So the only state treated as ready
/// is the idle input box, recognised by markers observed in Claude Code 2.1.x:
///
///     ────────────────────     ← rule
///     ❯ draft text             ← box (placeholder text is drawn dim)
///     ────────────────────     ← rule
///       footer · esc to interrupt · draft stashed
///
/// Anything that doesn't match exactly is `.unavailable`, so a UI change in Claude Code
/// makes switching wait rather than type blind.
public enum ClaudePrompt {
    public struct Cell: Equatable, Sendable {
        public var text: String
        public var dim: Bool
        public init(text: String, dim: Bool = false) { self.text = text; self.dim = dim }
    }

    public enum State: Equatable, Sendable {
        /// No idle input box on screen (a dialog, a picker, or not Claude Code at all).
        case unavailable
        /// A turn is running; dialogs can appear at any moment.
        case busy
        /// The input box is idle. `hasDraft`: the user typed something. `hasStash`: a stashed draft exists.
        case ready(hasDraft: Bool, hasStash: Bool)
    }

    static let promptGlyph = "❯"
    static let busyMarker = "esc to interrupt"
    static let stashMarker = "draft stashed"

    public static func classify(rows: [[Cell]]) -> State {
        let texts = rows.map { $0.map(\.text).joined() }
        guard let (top, bottom) = inputBox(texts) else { return .unavailable }

        let footer = texts[(bottom + 1)...]
        // Option lists (`❯ Yes`) below the box mean a dialog owns the keyboard.
        if footer.contains(where: { trimmed($0).hasPrefix(promptGlyph) }) { return .unavailable }
        let footerText = footer.joined(separator: "\n")
        if footerText.contains(busyMarker) { return .busy }

        let hasDraft = ((top + 1)..<bottom).contains { r in
            rows[r].enumerated().contains { i, cell in
                // Skip the glyph and the separator after it on the first box line.
                if r == top + 1, i < 2 { return false }
                return !cell.dim && !isBlank(cell.text)
            }
        }
        return .ready(hasDraft: hasDraft, hasStash: footerText.contains(stashMarker))
    }

    /// The bottom-most `rule / ❯ … / rule` block, as (top rule, bottom rule) row indices.
    static func inputBox(_ texts: [String]) -> (Int, Int)? {
        var bottom = texts.count - 1
        while bottom > 0 {
            if isRule(texts[bottom]),
               let top = (0..<bottom).last(where: { isRule(texts[$0]) }),
               bottom - top >= 2, texts[top + 1].hasPrefix(promptGlyph) {
                return (top, bottom)
            }
            bottom -= 1
        }
        return nil
    }

    static func isRule(_ s: String) -> Bool {
        let t = trimmed(s)
        return t.count >= 8 && t.allSatisfy { $0 == "─" }
    }

    static func trimmed(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\u{a0}\u{0}")))
    }

    static func isBlank(_ s: String) -> Bool { trimmed(s).isEmpty }
}

/// Decides what to type to switch a live session's model, given what's on screen.
public enum ModelSwitchPlan {
    public enum Step: Equatable, Sendable {
        /// Not safe yet; try again later.
        case wait
        /// Write each chunk to the PTY in order, as separate writes.
        case send([String])
        /// Can never be sent (invalid name): forget it.
        case drop
    }

    /// Don't type while the user is typing: their keys may not have reached the screen yet.
    public static let quietPeriod: Double = 0.5
    /// Claude Code's stash key: moves a draft aside and restores it after the next command.
    public static let stashKey = "\u{13}"

    public static func step(for choice: ModelChoice, state: ClaudePrompt.State,
                            secondsSinceUserInput: Double) -> Step {
        guard let command = choice.slashCommand else { return .drop }
        guard secondsSinceUserInput >= quietPeriod else { return .wait }
        switch state {
        case .unavailable, .busy:
            return .wait
        case .ready(hasDraft: false, _):
            return .send([command, "\r"])
        case .ready(hasDraft: true, hasStash: false):
            // Stash the draft so the command doesn't get appended to it; Claude Code puts it back.
            return .send([stashKey, command, "\r"])
        case .ready(hasDraft: true, hasStash: true):
            // Stashing now would overwrite the user's own stash, and Ctrl+S on an empty box would
            // pop it into the command line. Wait until they send their draft.
            return .wait
        }
    }
}

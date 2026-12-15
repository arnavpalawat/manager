import Foundation

/// Controls for a Claude session's agents, delivered by typing into the orchestrator's terminal.
///
/// There is no public API to stop or message an in-process subagent from outside Claude Code,
/// so Stop and Message are *requests* to the orchestrator model, not guarantees. Interrupt is
/// the Esc key, which Claude Code handles directly.
///
/// Everything interpolated into typed text is sanitised: descriptions come from transcript
/// files and must never be able to inject control sequences or extra lines into the terminal.
public enum AgentControl {
    public enum Action: Equatable, Sendable {
        case interrupt
        case stop(agentId: String, agentType: String?, description: String?)
        case message(agentId: String, agentType: String?, text: String)
    }

    public static let maxMessageLength = 2_000

    /// Single line, printable characters only, length-capped.
    public static func sanitize(_ s: String, max: Int = 300) -> String {
        var out = ""
        var lastWasSpace = false
        for scalar in s.unicodeScalars {
            let props = scalar.properties
            let isSpaceLike = scalar.properties.isWhitespace
            // Drop control (Cc), format (Cf: bidi overrides, zero-width), and unassigned/private chars.
            switch props.generalCategory {
            case .control, .format, .unassigned, .privateUse, .surrogate:
                if isSpaceLike, !lastWasSpace, !out.isEmpty { out.append(" "); lastWasSpace = true }
                continue
            default: break
            }
            if isSpaceLike {
                if !lastWasSpace, !out.isEmpty { out.append(" ") }
                lastWasSpace = true
            } else {
                out.unicodeScalars.append(scalar)
                lastWasSpace = false
            }
        }
        let trimmed = out.trimmingCharacters(in: .whitespaces)
        return trimmed.count > max ? String(trimmed.prefix(max)) + "…" : trimmed
    }

    /// Agent ids are interpolated verbatim, so they must be plain identifiers.
    static func isPlainID(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 128 && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// The prompt line typed into the orchestrator (nil for interrupt, or if inputs are unusable).
    public static func prompt(for action: Action) -> String? {
        switch action {
        case .interrupt:
            return nil
        case .stop(let id, let type, let desc):
            guard isPlainID(id) else { return nil }
            let what = [type.map { sanitize($0, max: 60) }, desc.map { "\"\(sanitize($0, max: 120))\"" }]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
            return "Stop subagent \(id)\(what.isEmpty ? "" : " (\(what))") now. Do not start a replacement; tell me once it has stopped."
        case .message(let id, let type, let text):
            let body = sanitize(text, max: maxMessageLength)
            guard isPlainID(id), !body.isEmpty else { return nil }
            let who = type.map { " (\(sanitize($0, max: 60)))" } ?? ""
            return "Send this message to subagent \(id)\(who) and tell me its reply: \(body)"
        }
    }

    /// What is written to the PTY, in order. Text and Enter are separate writes so Claude Code's
    /// paste detection doesn't swallow the Enter as a newline inside the prompt.
    public static func keystrokes(for action: Action) -> [String]? {
        if case .interrupt = action { return ["\u{1b}"] }
        guard let p = prompt(for: action) else { return nil }
        return [p, "\r"]
    }

    /// Human-readable description shown in the confirmation bar.
    public static func preview(for action: Action) -> String? {
        if case .interrupt = action { return "Press Esc in the orchestrator terminal (interrupts its current turn)." }
        return prompt(for: action).map { "Type into the orchestrator: “\($0)”" }
    }
}

/// Which Claude model a terminal's `claude` sessions should use.
///
/// `.inherit` means "don't choose": new sessions get Claude Code's own default
/// (settings file / account default), and a live session is reset with `/model default`.
/// Names are aliases (`opus`, `sonnet`, …) or full model ids; they are typed into
/// terminals and written to files, so only a strict character set is accepted.
public enum ModelChoice: Hashable, Sendable {
    case inherit
    case named(String)

    /// What the dropdowns offer. Aliases always resolve to the latest model of that family.
    public static let catalog: [ModelChoice] = [
        .inherit, .named("fable"), .named("opus"), .named("sonnet"), .named("haiku"),
    ]

    public static let maxNameLength = 100

    /// Letters, digits and `. _ - [ ]` (the brackets allow ids like `opus[1m]`).
    public static func isValidName(_ s: String) -> Bool {
        !s.isEmpty && s.count <= maxNameLength && s.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || "._-[]".contains($0))
        }
    }

    /// Parses a stored value: empty → `.inherit`, valid name → `.named`, anything else → nil.
    public init?(storedValue: String) {
        if storedValue.isEmpty { self = .inherit; return }
        guard Self.isValidName(storedValue) else { return nil }
        self = .named(storedValue)
    }

    /// Round-trips through `init(storedValue:)`.
    public var storedValue: String {
        switch self {
        case .inherit: return ""
        case .named(let n): return n
        }
    }

    /// The name to launch `claude --model` with; nil for `.inherit` or an invalid name.
    public var launchName: String? {
        guard case .named(let n) = self, Self.isValidName(n) else { return nil }
        return n
    }

    public var displayName: String {
        switch self {
        case .inherit: return "Default"
        case .named(let n): return n.prefix(1).uppercased() + n.dropFirst()
        }
    }

    /// A pane's own choice wins; otherwise the global one applies.
    public static func effective(override: ModelChoice?, global: ModelChoice) -> ModelChoice {
        override ?? global
    }

    /// The slash command that switches a live Claude Code session, without the Enter.
    /// nil when the name is unusable (never typed into a terminal).
    public var slashCommand: String? {
        switch self {
        case .inherit: return "/model default"
        case .named: return launchName.map { "/model " + $0 }
        }
    }
}

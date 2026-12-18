import Foundation

/// Whether a session's prompt cache is still alive, as far as Claude Code's status line tells us.
public enum CacheWarmth: Equatable, Sendable {
    case warm, cold
    /// No `prompt_cache` data (older Claude Code, or no response yet). Treated as warm when costing
    /// a switch: a needless warning is cheaper than a silent full re-read.
    case unknown

    /// `warm` says so unless `expires_at` has already passed; with no `warm`, `expires_at` decides.
    public init(_ cache: StatusSnapshot.PromptCache?, now: Date) {
        let expired = cache?.expiresAt.map { $0 <= now.timeIntervalSince1970 }
        switch (cache?.warm, expired) {
        case (false, _), (_, true): self = .cold
        case (true, _), (nil, false): self = .warm
        default: self = .unknown
        }
    }

    /// True for the eval/plain-bool callers; unknown counts as warm.
    var mayBeWarm: Bool { self != .cold }
}

/// What switching a live session's model costs in re-processed prompt tokens, and whether to
/// ask the user first. Prompt caches are per model: the next request after a switch re-writes the
/// whole context to the new model's cache. A cold cache pays that anyway, so the switch is free.
public struct ModelSwitchCost: Equatable, Sendable {
    /// Ask at or above this many marginal tokens.
    public static let warnTokens = 50_000
    /// Never ask below this many (documented floor; `warnTokens` is the operative threshold).
    public static let ignoreTokens = 10_000

    public let marginalTokens: Int
    public var warn: Bool { marginalTokens >= max(Self.warnTokens, Self.ignoreTokens) }

    public init(marginalTokens: Int) { self.marginalTokens = max(0, marginalTokens) }

    /// `contextTokens` nil (nothing known yet, e.g. no response or just after /compact) costs nothing:
    /// without data the switch is typed as it always was.
    public static func assess(contextTokens: Int?, warmth: CacheWarmth, from: ModelChoice, to: ModelChoice) -> ModelSwitchCost {
        guard from != to, warmth.mayBeWarm, let n = contextTokens, n > 0 else { return ModelSwitchCost(marginalTokens: 0) }
        return ModelSwitchCost(marginalTokens: n)
    }

    /// "150k" / "1.2M" style, rounded to a readable size.
    public static func formatTokens(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return "\(Int((Double(n) / 1_000).rounded()))k" }
        return "\(n)"
    }

    /// Button/notice text; nil when no warning is due.
    public var message: String? {
        warn ? "re-reads ~\(Self.formatTokens(marginalTokens)) tokens" : nil
    }
}

extension ModelSwitchPlan {
    /// What to do when a live session is on `live` and the pane's choice becomes `target`.
    public enum Decision: Equatable, Sendable {
        /// Nothing to type (same model, or an unusable name).
        case none
        /// Type it (when the prompt is ready), as always.
        case type
        /// Costly: let the user choose between switching now and the next launch.
        case ask(ModelSwitchCost)
    }

    /// Whether this transition types a live `/model` into an idle, ready session. Subagent and
    /// fallback changes never do: only the main model is switched live.
    public static func typesLiveSwitch(from: ModelChoice, to: ModelChoice) -> Bool {
        guard from != to else { return false }
        if case .send = step(for: to, state: .ready(hasDraft: false, hasStash: false),
                             secondsSinceUserInput: quietPeriod) { return true }
        return false
    }

    /// The model a running session is on, given which session it is. `recorded` is the process
    /// group `live` was tracked for. A different (or first-seen) one means the session restarted
    /// and read its launch file, so `live` is what that file held (`launchModel`), not what was
    /// last typed into the old session. `changed` is true only for a restart seen after tracking began.
    public static func reconcileLive(live: ModelChoice, recorded: Int32?, current: Int32,
                                     launchModel: ModelChoice) -> (live: ModelChoice, changed: Bool) {
        guard let recorded, recorded != current else { return (live, false) }
        return (launchModel, true)
    }

    public static func decide(live: ModelChoice, target: ModelChoice, contextTokens: Int?, warmth: CacheWarmth) -> Decision {
        guard typesLiveSwitch(from: live, to: target) else { return .none }
        let cost = ModelSwitchCost.assess(contextTokens: contextTokens, warmth: warmth, from: live, to: target)
        return cost.warn ? .ask(cost) : .type
    }
}

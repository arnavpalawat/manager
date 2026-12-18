import XCTest
@testable import ManagerKit

/// The ONLY place to update when the feature lands.
enum ProfileEvalSubject {
    /// Warning text shown for a profile that silently makes built-in subagents pricier. 
    static func warning(for profile: ModelProfile) -> String? { profile.subagentCostWarning }
    /// Every profile a user can get without typing one: Default plus the opt-in presets.
    static func builtInProfiles() -> [ModelProfile] {
        var set = ProfileSet()
        for p in ProfileSet.presets { set.addPreset(p) }
        return set.profiles
    }
}

/// Claude Code subagent-model semantics (docs: code.claude.com/docs/en/sub-agents, "Model resolution precedence").
enum ClaudeModelSemantics {
    enum Tier: Int, Comparable {
        case haiku = 0, sonnet, opus
        static func < (a: Tier, b: Tier) -> Bool { a.rawValue < b.rawValue }
    }
    /// nil = unknown tier ("fable", claude-fable-5-2: price tier not verified, so excluded from comparisons).
    static func tier(_ name: String) -> Tier? {
        switch name { case "haiku": return .haiku; case "sonnet": return .sonnet; case "opus": return .opus; default: return nil }
    }
    /// UNVERIFIED: model a session uses when orchestrator is `.inherit` (account/settings default). Assumed sonnet.
    static let assumedAccountDefault = "sonnet"
    /// Docs ("Built-in subagents"): Explore runs on the parent conversation's model; when the parent runs Fable it
    /// runs on the Opus alias (subscription, Console account or gateway; it stays on Fable on Bedrock/Vertex/Foundry).
    /// UNVERIFIED for the user's account type (assumes subscription or Console).
    static func exploreModel(parent: String) -> String { parent == "fable" ? "opus" : parent }

    struct Models: Equatable { var explore: String; var plan: String; var generalPurpose: String }

    /// Docs precedence: per-invocation > definition `model` field (Explore=its default above, Plan=inherit) >
    /// CLAUDE_CODE_SUBAGENT_MODEL (only general-purpose, which has no model field) > parent.
    /// FORCE makes every subagent use the named model. The shell only exports env vars when a subagent model is set,
    /// so FORCE without a subagent model has no effect.
    static func effective(_ c: LaunchConfig) -> Models {
        let parent = c.orchestrator.launchName ?? assumedAccountDefault
        guard let sub = c.subagent.launchName else {
            return Models(explore: exploreModel(parent: parent), plan: parent, generalPurpose: parent)
        }
        if c.forceSubagent { return Models(explore: sub, plan: sub, generalPurpose: sub) }
        return Models(explore: exploreModel(parent: parent), plan: parent, generalPurpose: sub)
    }
}

final class ProfileEvalTests: EvalCase {
    private struct Combo { let cfg: LaunchConfig; let profile: ModelProfile }

    private func combos() -> [Combo] {
        var out: [Combo] = []
        for o in ModelChoice.catalog { for s in ModelChoice.catalog { for f in [false, true] {
            let p = ModelProfile(id: UUID(uuidString: "00000000-0000-0000-0000-%012d".replacingOccurrences(of: "%012d", with: String(format: "%012d", out.count + 1)))!,
                                 name: "o=\(o.storedValue) s=\(s.storedValue) f=\(f)", orchestrator: o, subagent: s, forceSubagent: f)
            out.append(Combo(cfg: p.launchConfig, profile: p))
        } } }
        return out
    }

    /// (upgrade on Explore/Plan, any downgrade on built-ins, any unknown comparison)
    private func classify(_ m: ClaudeModelSemantics.Models, base: ClaudeModelSemantics.Models) -> (up: Bool, down: Bool, unknown: Bool) {
        var up = false, down = false, unknown = false
        for (n, b, isUpgradeTracked) in [(m.explore, base.explore, true), (m.plan, base.plan, true), (m.generalPurpose, base.generalPurpose, false)] {
            guard let nt = ClaudeModelSemantics.tier(n), let bt = ClaudeModelSemantics.tier(b) else {
                if n != b { unknown = true }
                continue
            }
            if nt > bt && isUpgradeTracked { up = true }
            if nt < bt { down = true }
        }
        return (up, down, unknown)
    }

    /// What the guardrail is about: the *subagent settings* making built-ins pricier. Choosing a pricier
    /// orchestrator is a deliberate main-model choice, so each profile is compared with itself minus its
    /// subagent settings (same orchestrator, subagent inherited, no force).
    private func reference(_ c: LaunchConfig) -> ClaudeModelSemantics.Models {
        ClaudeModelSemantics.effective(LaunchConfig(orchestrator: c.orchestrator))
    }

    func testProfileCombinations() {
        let base = ClaudeModelSemantics.effective(ModelProfile.builtInDefault.launchConfig)
        XCTAssertEqual(base.explore, ClaudeModelSemantics.assumedAccountDefault)  // Explore follows a non-Fable parent
        let all = combos()
        XCTAssertEqual(all.count, 5 * 5 * 2)

        var silent = 0, warned = 0, falseW = 0, down = 0, excluded = 0
        for c in all {
            let r = classify(ClaudeModelSemantics.effective(c.cfg), base: reference(c.cfg))
            let w = ProfileEvalSubject.warning(for: c.profile)
            if r.unknown { excluded += 1 }
            if r.up { if w == nil { silent += 1 } else { warned += 1 } }
            else if w != nil && !r.unknown { falseW += 1 }
            if r.down { down += 1 }
        }
        // Determinism / self-consistency invariants.
        let again = combos().map { classify(ClaudeModelSemantics.effective($0.cfg), base: reference($0.cfg)).up }
        XCTAssertEqual(again, all.map { classify(ClaudeModelSemantics.effective($0.cfg), base: reference($0.cfg)).up })
        XCTAssertEqual(silent + warned, all.filter { classify(ClaudeModelSemantics.effective($0.cfg), base: reference($0.cfg)).up }.count)
        // Only force can move Explore/Plan off the parent's model, so every upgrade must be a forced one.
        XCTAssertTrue(all.filter { classify(ClaudeModelSemantics.effective($0.cfg), base: reference($0.cfg)).up }.allSatisfy { $0.cfg.forceSubagent })

        let lean = ProfileEvalSubject.builtInProfiles().filter { !$0.isDefault }.contains {
            let r = classify(ClaudeModelSemantics.effective($0.launchConfig), base: reference($0.launchConfig))
            return !r.up && !r.unknown
        }

        record("combos.total", Double(all.count), unit: "count", better: .equal, note: "orchestrator x subagent x force combinations enumerated.")
        record("combos.excluded_unknown_tier", Double(excluded), unit: "count", better: .equal, note: "Combos with a fable (unknown price tier) comparison; excluded from upgrade counts.")
        record("upgrades.silent_upgrade_profiles", Double(silent), unit: "count", better: .lower, truth: 0, note: "Profiles whose subagent settings move Explore or Plan to a pricier tier than the same orchestrator alone, with no warning.")
        record("upgrades.warned_upgrades", Double(warned), unit: "count", better: .higher, note: "Upgrading profiles that do carry a warning.")
        record("upgrades.false_warnings", Double(falseW), unit: "count", better: .lower, truth: 0, note: "Warnings on profiles that upgrade nothing (known tiers).")
        record("downgrades.downgrade_profiles", Double(down), unit: "count", better: .equal, note: "Informational: profiles whose subagent settings make a built-in cheaper than the orchestrator alone; may change prompt results.")
        record("lean.lean_profile_available", lean ? 1 : 0, unit: "count", better: .higher, truth: 1, note: "1 if a built-in non-Default profile never upgrades Explore/Plan.")
    }
}

import XCTest
@testable import ManagerKit

/// Adapter between the eval and the code under test.
///
/// The ONLY place to update when the feature lands.
///
/// Now: ManagerKit's `ModelSwitchPlan.typesLiveSwitch` (the same function ModelAttachment uses) and
/// `ModelSwitchPlan.decide` / `ModelSwitchCost` (warn at >= 50k marginal tokens on a warm cache).
/// Baseline was: always type on a main-model change, never warn.
enum ModelSwitchEvalSubject {
    /// Whether the code types a live `/model` into an idle session for this transition.
    static func typesLiveSwitch(from: ModelChoice, to: ModelChoice) -> Bool {
        ModelSwitchPlan.typesLiveSwitch(from: from, to: to)
    }

    /// Warning shown to the user before a costly switch.
    static func warning(contextTokens: Int, cacheWarm: Bool, from: ModelChoice, to: ModelChoice) -> String? {
        guard ModelSwitchPlan.typesLiveSwitch(from: from, to: to) else { return nil }
        return ModelSwitchCost.assess(contextTokens: contextTokens, warmth: cacheWarm ? .warm : .cold, from: from, to: to).message
    }

    /// What the app does when a dropdown change arrives for a session currently on `live`.
    static func decision(live: ModelChoice, target: ModelChoice, contextTokens: Int, cacheWarm: Bool) -> ModelSwitchPlan.Decision {
        ModelSwitchPlan.decide(live: live, target: target, contextTokens: contextTokens, warmth: cacheWarm ? .warm : .cold)
    }
}

final class ModelSwitchEvalTests: EvalCase {
    struct Transition { let id: String; let from: ModelChoice; let to: ModelChoice; let modelDiffers: Bool }

    // Assumption: `.inherit` resolves (via Claude Code's own default) to a model other than "opus".
    // Manager cannot see what the default resolves to, so this is unverified.
    static let transitions: [Transition] = [
        Transition(id: "same", from: .named("opus"), to: .named("opus"), modelDiffers: false),
        Transition(id: "diff", from: .named("sonnet"), to: .named("opus"), modelDiffers: true),
        Transition(id: "inherit_to_named", from: .inherit, to: .named("opus"), modelDiffers: true),
        Transition(id: "named_to_inherit", from: .named("opus"), to: .inherit, modelDiffers: true),
    ]
    static let contexts = [5_000, 40_000, 120_000, 180_000]
    static let costlyThreshold = 50_000
    static let falseWarnThreshold = 10_000

    /// Marginal tokens re-processed uncached because of the switch (cold cache pays it anyway).
    static func truthMarginal(ctx: Int, warm: Bool, differs: Bool) -> Int { (warm && differs) ? ctx : 0 }

    func testSwitchMatrix() {
        var truthTotal = 0, actualTotal = 0, unwarnedCostly = 0, falseWarnings = 0, costlyTruth = 0
        var typedCount = 0, scenarios = 0, neverTypedMismatch = 0

        for ctx in Self.contexts {
            for warm in [true, false] {
                for t in Self.transitions {
                    scenarios += 1
                    let typed = ModelSwitchEvalSubject.typesLiveSwitch(from: t.from, to: t.to)
                    let truth = Self.truthMarginal(ctx: ctx, warm: warm, differs: t.modelDiffers)
                    // What today's code actually causes: a typed switch to a different model busts a warm cache.
                    let actual = typed ? Self.truthMarginal(ctx: ctx, warm: warm, differs: true) : 0
                    let warning = ModelSwitchEvalSubject.warning(contextTokens: ctx, cacheWarm: warm, from: t.from, to: t.to)
                    let tag = "\(ctx / 1000)k.\(warm ? "warm" : "cold").\(t.id)"

                    // Invariants true before and after: same choice never types.
                    if t.from == t.to { XCTAssertFalse(typed, tag) }
                    if typed { typedCount += 1 }
                    if typed != t.modelDiffers { neverTypedMismatch += 1 }
                    truthTotal += truth
                    actualTotal += actual
                    if truth >= Self.costlyThreshold { costlyTruth += 1 }
                    if actual >= Self.costlyThreshold && warning == nil { unwarnedCostly += 1 }
                    if warning != nil && actual < Self.falseWarnThreshold { falseWarnings += 1 }
                    record("matrix.\(tag).marginal_tokens", Double(actual), unit: "tokens", better: .lower,
                           truth: Double(truth), note: "Uncached tokens re-processed on the next request because of this switch.")
                }
            }
        }
        XCTAssertEqual(scenarios, 32)

        record("matrix.total_marginal_tokens", Double(actualTotal), unit: "tokens", better: .lower,
               truth: Double(truthTotal), note: "Sum of marginal re-processed tokens across the 32-scenario matrix if every typed switch is followed by a request.")
        record("matrix.live_switches_typed", Double(typedCount), unit: "count", better: .lower,
               note: "Scenarios (of 32) where today's code types a live /model.")
        record("matrix.typed_vs_model_change_mismatch", Double(neverTypedMismatch), unit: "count", better: .equal, truth: 0,
               note: "Scenarios where typing a switch disagrees with whether the model really differs.")
        record("matrix.unwarned_costly_switches", Double(unwarnedCostly), unit: "count", better: .lower, truth: 0,
               note: "Switches with marginal cost >= 50k tokens and no warning shown.")
        record("matrix.costly_switches", Double(costlyTruth), unit: "count", better: .equal, truth: Double(costlyTruth),
               note: "Reference denominator (constant by design): ground-truth count of scenarios with marginal cost >= 50k tokens.")
        record("matrix.false_warnings", Double(falseWarnings), unit: "count", better: .lower, truth: 0,
               note: "Warnings shown when the marginal cost is < 10k tokens.")
    }

    func testFiddleSequence() {
        let ctx = 150_000
        let start = ModelChoice.named("sonnet")
        let steps: [ModelChoice] = [.named("opus"), .named("haiku"), .named("opus"), .named("sonnet")]
        // The running session stays on `live` until something is typed. A warned switch is only
        // asked about, and here the user declines each one (it is their choice; they fiddle back to start).
        var live = start
        var typed = 0, warned = 0
        for s in steps {
            switch ModelSwitchEvalSubject.decision(live: live, target: s, contextTokens: ctx, cacheWarm: true) {
            case .type: typed += 1; live = s
            case .ask: warned += 1
            case .none: break
            }
        }
        XCTAssertEqual(live, start)
        XCTAssertLessThanOrEqual(typed, steps.count)

        record("fiddle.cache_busts", Double(typed), unit: "count", better: .lower, truth: 0,
               note: "Live /model switches typed while fiddling 4 times in a 150k warm session (no request between; final model == start). Warned switches count as typed only if the user accepts; here they decline.")
        record("fiddle.tokens_exposed", Double(typed * ctx), unit: "tokens", better: .lower, truth: 0,
               note: "Tokens re-written to cache if each typed switch were followed by a request; truth is 0 since the final model equals the cached one.")
        record("fiddle.warnings_shown", Double(warned), unit: "count", better: .higher,
               note: "Warnings shown across the 4 changes (the last returns to the live model, so nothing is asked).")
    }

    /// Weakness probe: with no cache data (older Claude Code) a switch is assumed warm, so a cold
    /// cache still gets warned about. Counts those over-warnings.
    func testUnknownWarmthOverWarns() {
        var overWarned = 0
        for ctx in Self.contexts {
            for t in Self.transitions where t.modelDiffers {
                let d = ModelSwitchPlan.decide(live: t.from, target: t.to, contextTokens: ctx, warmth: .unknown)
                if case .ask = d { overWarned += 1 }
            }
        }
        record("matrix.unknown_warmth_warnings", Double(overWarned), unit: "count", better: .lower, truth: 0,
               note: "Warnings shown when prompt_cache data is missing (cache state unknown, truth may be cold). 3 differing transitions x contexts >= 50k.")
    }

    func testDeterministic() {
        let a = Self.transitions.map { ModelSwitchEvalSubject.typesLiveSwitch(from: $0.from, to: $0.to) }
        let b = Self.transitions.map { ModelSwitchEvalSubject.typesLiveSwitch(from: $0.from, to: $0.to) }
        XCTAssertEqual(a, b)
    }
}

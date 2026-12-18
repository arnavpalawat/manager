import XCTest
@testable import ManagerKit

/// What Manager reports for a status-line stream.
struct UsageReport {
    var tokens: Int
    var costUSD: Double
    /// nil = Manager does not report it.
    var cacheHitRatio: Double?
    /// nil = Manager does not report it per pane.
    var contextFillPercent: Double?
}

/// Adapter to the code under test. The ONLY place to update when the feature lands.
/// Feeds each status JSON through StatusSnapshot.parse + UsageLedger.record. Tokens and cache hit
/// ratio come from the ledger (per-request counting); context fill from the newest snapshot that has one.
enum UsageEvalSubject {
    static let utc: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }()

    static func report(frames: [UsageSim.Frame]) -> (UsageReport, parsedAll: Bool) {
        var ledger = UsageLedger()
        var ok = true
        var fill: Double?
        for f in frames {
            guard let s = StatusSnapshot.parse(f.data) else { ok = false; continue }
            ledger.record(s, now: Date(timeIntervalSince1970: f.time), calendar: utc)
            if let p = s.contextFillPercent { fill = p }
        }
        return (UsageReport(tokens: ledger.tokens, costUSD: ledger.costUSD, cacheHitRatio: ledger.cacheHitRatio, contextFillPercent: fill), ok)
    }
}

final class UsageEvalTests: EvalCase {
    func testSimulatorSelfConsistency() throws {
        for sc in UsageSim.scenarios() {
            XCTAssertEqual(sc.frames.map(\.data), sc.frames.map(\.data), "deterministic")
            XCTAssertEqual(sc.frames.map(\.data), UsageSim.render(sc.events).map(\.data), sc.name)
            var finalCost: [String: Double] = [:]
            var lastCost: [String: Double] = [:]
            for f in sc.frames {
                let o = try XCTUnwrap(JSONSerialization.jsonObject(with: f.data) as? [String: Any], sc.name)
                let cw = try XCTUnwrap(o["context_window"] as? [String: Any])
                let cost = try XCTUnwrap((o["cost"] as? [String: Any])?["total_cost_usd"] as? Double)
                XCTAssertGreaterThanOrEqual(cost, lastCost[f.session] ?? 0, "cost monotone within session")
                lastCost[f.session] = cost; finalCost[f.session] = cost
                if f.isCompact {
                    XCTAssertTrue(cw["current_usage"] is NSNull); XCTAssertEqual(cw["total_input_tokens"] as? Int, 0)
                } else {
                    let u = try XCTUnwrap(cw["current_usage"] as? [String: Int])
                    let sum = u["input_tokens"]! + u["cache_creation_input_tokens"]! + u["cache_read_input_tokens"]!
                    XCTAssertEqual(cw["total_input_tokens"] as? Int, sum, "\(sc.name): total_input = sum of input parts")
                    XCTAssertNotNil(o["prompt_cache"] as? [String: Any])
                }
            }
            XCTAssertEqual(finalCost.values.reduce(0, +), sc.calls.reduce(0) { $0 + $1.cost }, accuracy: 1e-9, sc.name)
            XCTAssertFalse(sc.calls.isEmpty)
        }
    }

    func testRecordScenarios() {
        var sumRep = 0.0, sumTruth = 0.0, costRep = 0.0, costTruth = 0.0
        var hitErrs: [Double] = [], fillReported = 0.0
        let scs = UsageSim.scenarios()
        for sc in scs {
            let t = UsageSim.truth(sc)
            let (r, ok) = UsageEvalSubject.report(frames: sc.frames)
            XCTAssertTrue(ok, "\(sc.name): every simulated frame parses")
            XCTAssertGreaterThanOrEqual(r.tokens, 0); XCTAssertGreaterThanOrEqual(r.costUSD, 0)
            let n = sc.name
            record("\(n).tokens.reported", Double(r.tokens), unit: "tokens", better: .equal, truth: Double(t.tokens),
                   note: "Tokens Manager's ledger reports (today: context-size deltas, not processed tokens).")
            let tokErr = Self.relativeErrorPercent(Double(r.tokens), truth: Double(t.tokens))
            record("\(n).tokens.relative_error", tokErr, unit: "%", better: .lower, truth: 0,
                   note: "Relative error of reported tokens vs sum(input+cache_creation+cache_read+output).")
            record("\(n).cost.reported", r.costUSD, unit: "usd", better: .equal, truth: t.cost,
                   note: "Cost Manager's ledger reports for the window.")
            let costErr = Self.relativeErrorPercent(r.costUSD, truth: t.cost)
            record("\(n).cost.relative_error", costErr, unit: "%", better: .lower, truth: 0,
                   note: "Relative error of reported cost vs price-table truth.")
            let hitTruthPct = t.cacheHitRatio * 100
            let hitErr = r.cacheHitRatio.map { abs($0 * 100 - hitTruthPct) } ?? hitTruthPct
            record("\(n).cache_hit.abs_error_pp", hitErr, unit: "pp", better: .lower, truth: 0,
                   note: "Cache hit ratio abs error in percentage points; nil (not reported) counts as full truth.")
            record("\(n).context_fill.reported", r.contextFillPercent == nil ? 0 : 1, unit: "count", better: .higher, truth: 1,
                   note: "1 if per-pane context fill is reported (truth fill \(String(format: "%.2f", t.finalContextFillPercent))%).")
            let fillErr = r.contextFillPercent.map { abs($0 - t.finalContextFillPercent) } ?? t.finalContextFillPercent
            record("\(n).context_fill.abs_error_pp", fillErr, unit: "pp", better: .lower, truth: 0,
                   note: "Abs error of reported per-pane context fill vs truth; nil (not reported) counts as full truth.")
            record("\(n).context_fill.truth_percent", t.finalContextFillPercent, unit: "%", better: .equal,
                   note: "Ground-truth final context fill of the last call (prompt tokens / window).")
            sumRep += Double(r.tokens); sumTruth += Double(t.tokens)
            costRep += r.costUSD; costTruth += t.cost
            hitErrs.append(hitErr); fillReported += r.contextFillPercent == nil ? 0 : 1
        }
        record("all.tokens.relative_error", Self.relativeErrorPercent(sumRep, truth: sumTruth), unit: "%", better: .lower, truth: 0,
               note: "Aggregate token error across all scenarios.")
        record("all.cost.relative_error", Self.relativeErrorPercent(costRep, truth: costTruth), unit: "%", better: .lower, truth: 0,
               note: "Aggregate cost error across all scenarios.")
        record("all.cache_hit.abs_error_pp", hitErrs.reduce(0, +) / Double(hitErrs.count), unit: "pp", better: .lower, truth: 0,
               note: "Mean cache-hit-ratio error across scenarios.")
        record("all.context_fill.reported_fraction", fillReported / Double(scs.count), unit: "ratio", better: .higher, truth: 1,
               note: "Fraction of scenarios where context fill is reported.")
    }

    /// Opt-in: MANAGER_EVAL_TRANSCRIPTS=<dir of transcript .jsonl>. Records aggregates only.
    func testRealTranscriptsAggregate() throws {
        guard let dir = ProcessInfo.processInfo.environment["MANAGER_EVAL_TRANSCRIPTS"], !dir.isEmpty else {
            throw XCTSkip("MANAGER_EVAL_TRANSCRIPTS not set")
        }
        let calls = UsageSim.callsFromTranscripts(directory: dir)
        guard !calls.isEmpty else { throw XCTSkip("no assistant usage found under MANAGER_EVAL_TRANSCRIPTS") }
        // One synthesized frame per call, ordered by time (stable for ties), all counted by the ledger.
        let events = calls.enumerated().sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }
            .map { UsageSim.Event.call($0.element) }
        let frames = UsageSim.render(events)
        let (r, ok) = UsageEvalSubject.report(frames: frames)
        XCTAssertTrue(ok)
        // The ledger resets each (UTC) day, so truth is the calls whose frame lands on the last replayed day.
        let lastDay = UsageEvalSubject.utc.startOfDay(for: Date(timeIntervalSince1970: (frames.last?.time ?? 0)))
        let dayCalls = calls.filter { UsageEvalSubject.utc.startOfDay(for: Date(timeIntervalSince1970: $0.time + UsageSim.latency)) == lastDay }
        let tokens = dayCalls.reduce(0) { $0 + $1.processed }
        let cost = dayCalls.reduce(0.0) { $0 + $1.cost }
        let read = dayCalls.reduce(0) { $0 + $1.cacheRead }, prompt = dayCalls.reduce(0) { $0 + $1.promptTokens }
        record("real.calls", Double(calls.count), unit: "count", better: .equal, note: "Deduped assistant calls in the transcripts.")
        record("real.tokens.relative_error", Self.relativeErrorPercent(Double(r.tokens), truth: Double(tokens)), unit: "%",
               better: .lower, truth: 0, note: "Aggregate token error on real transcripts (ledger window = last UTC day replayed).")
        record("real.cost.relative_error", Self.relativeErrorPercent(r.costUSD, truth: cost), unit: "%", better: .lower, truth: 0,
               note: "Aggregate cost error vs the fixed price table on real transcripts (truth restricted to the ledger's last day).")
        let hit = prompt == 0 ? 0 : Double(read) / Double(prompt) * 100
        record("real.cache_hit.abs_error_pp", r.cacheHitRatio.map { abs($0 * 100 - hit) } ?? hit, unit: "pp", better: .lower, truth: 0,
               note: "Cache hit ratio error on real transcripts; not reported counts as full truth.")
    }
}

import Foundation

/// Deterministic Claude Code session simulator for the usage eval.
///
/// Generates, per API call, ground-truth usage and the exact statusLine JSON Claude Code would
/// emit after it (shape per code.claude.com/docs/en/statusline). No clocks, no randomness: every
/// number is a pure function of the scenario script.
enum UsageSim {
    /// Fixed ILLUSTRATIVE price table, USD per million tokens. Not real list prices: it only has to
    /// be one fixed table so cost truth is computable (cache read 0.1x, cache write 1.25x input).
    static let pricePerMTok = (input: 4.0, cacheWrite: 5.0, cacheRead: 0.4, output: 20.0)
    static let cacheTTLSeconds: Double = 300
    static let contextWindowSize = 200_000

    enum Kind: String { case first, normal, ttlMiss, postCompact, modelSwitch }

    struct Call {
        var session: String
        var model: String
        var time: Double            // unix seconds of the API response
        var input: Int
        var cacheCreation: Int
        var cacheRead: Int
        var output: Int
        var kind: Kind
        /// True when the status line never fires for this call (sparse refresh): it still happened
        /// (cost, request counter and cache totals advance) but no frame is emitted for it.
        var silent = false
        var processed: Int { input + cacheCreation + cacheRead + output }
        var promptTokens: Int { input + cacheCreation + cacheRead }
        var cost: Double {
            let p = pricePerMTok
            return (Double(input) * p.input + Double(cacheCreation) * p.cacheWrite
                    + Double(cacheRead) * p.cacheRead + Double(output) * p.output) / 1_000_000
        }
    }

    enum Event { case call(Call), compact(session: String, model: String, time: Double) }

    struct Frame {
        var session: String
        var time: Double            // when the status line fires (call time + latency)
        var data: Data
        /// total_input_tokens as emitted (0 right after /compact).
        var totalInput: Int
        var isCompact: Bool
    }

    /// Seconds between the API response and the status line firing.
    static let latency: Double = 2

    // MARK: scenario script builder

    struct Script {
        var events: [Event] = []
        private var ctx: [String: Int] = [:]      // prompt size of the session's last call
        private var pendingOut: [String: Int] = [:]
        private var last: [String: Double] = [:]
        private var cold: [String: Kind] = [:]
        private var model: [String: String] = [:]

        mutating func start(_ s: String, model m: String = "claude-opus-5-5") {
            ctx[s] = 0; pendingOut[s] = 0; cold[s] = .first; model[s] = m
        }

        mutating func turn(_ s: String, at t: Double, new: Int, out: Int) {
            let prefix = ctx[s] ?? 0, pend = pendingOut[s] ?? 0
            let prompt = prefix + new + pend
            let input = 20
            var kind = Kind.normal
            var read = prefix, creation = new + pend - input
            if let c = cold[s] { kind = c; read = 0; creation = prompt - input; cold[s] = nil }
            else if t - (last[s] ?? t) > cacheTTLSeconds { kind = .ttlMiss; read = 0; creation = prompt - input }
            events.append(.call(Call(session: s, model: model[s] ?? "claude-opus-5-5", time: t, input: input,
                                     cacheCreation: creation, cacheRead: read, output: out, kind: kind)))
            ctx[s] = prompt; pendingOut[s] = out; last[s] = t
        }

        mutating func compact(_ s: String, at t: Double, summaryTokens: Int = 12_000) {
            ctx[s] = summaryTokens; pendingOut[s] = 0; cold[s] = .postCompact
            events.append(.compact(session: s, model: model[s] ?? "claude-opus-5-5", time: t))
        }

        mutating func switchModel(_ s: String, to m: String) { model[s] = m; cold[s] = .modelSwitch }
    }

    // MARK: rendering to statusLine JSON

    private struct State {
        var cost = 0.0, requests = 0, misses = 0, expectedRebuilds = 0
        var read = 0, creation = 0, input = 0, writeTokens = 0, missRecache = 0
        var lastMissAt: Double?, lastCause: String?
    }

    /// Renders events into the statusLine JSON stream (sorted keys, so bytes are reproducible).
    static func render(_ events: [Event]) -> [Frame] {
        var st: [String: State] = [:]
        var frames: [Frame] = []
        for e in events {
            switch e {
            case .call(let c):
                var s = st[c.session] ?? State()
                s.cost += c.cost; s.requests += 1
                s.read += c.cacheRead; s.creation += c.cacheCreation; s.input += c.input
                s.writeTokens += c.cacheCreation
                switch c.kind {
                case .ttlMiss: s.misses += 1; s.missRecache += c.cacheCreation; s.lastMissAt = c.time; s.lastCause = "ttl_expired"
                case .modelSwitch: s.misses += 1; s.missRecache += c.cacheCreation; s.lastMissAt = c.time; s.lastCause = "model_changed"
                case .first, .postCompact: s.expectedRebuilds += 1
                case .normal: break
                }
                st[c.session] = s
                if c.silent { continue }
                let totalIn = c.promptTokens
                let denom = s.input + s.creation + s.read
                var pc: [String: Any] = [
                    "warm": true, "caching_observed": true, "ttl": "5m",
                    "expires_at": c.time + cacheTTLSeconds + latency,
                    "requests": s.requests, "misses": s.misses, "expected_rebuilds": s.expectedRebuilds,
                    "hit_ratio": denom == 0 ? 0.0 : Double(s.read) / Double(denom),
                    "cache_write_tokens": s.writeTokens, "miss_recache_tokens": s.missRecache,
                ]
                if let at = s.lastMissAt, let cause = s.lastCause {
                    pc["last_miss_at"] = at; pc["last_miss_cause"] = ["causes": [cause]]
                }
                let obj: [String: Any] = [
                    "session_id": c.session,
                    "model": ["id": c.model, "display_name": c.model],
                    "cost": ["total_cost_usd": s.cost],
                    "context_window": [
                        "total_input_tokens": totalIn, "total_output_tokens": c.output,
                        "context_window_size": contextWindowSize,
                        "used_percentage": Int((Double(totalIn) / Double(contextWindowSize) * 100).rounded()),
                        "remaining_percentage": 100 - Int((Double(totalIn) / Double(contextWindowSize) * 100).rounded()),
                        "current_usage": ["input_tokens": c.input, "output_tokens": c.output,
                                          "cache_creation_input_tokens": c.cacheCreation,
                                          "cache_read_input_tokens": c.cacheRead],
                    ] as [String: Any],
                    "prompt_cache": pc,
                    "rate_limits": ["five_hour": ["used_percentage": 10.0, "resets_at": c.time + 10_000],
                                    "seven_day": ["used_percentage": 5.0, "resets_at": c.time + 400_000]],
                ]
                frames.append(Frame(session: c.session, time: c.time + latency, data: json(obj),
                                    totalInput: totalIn, isCompact: false))
            case .compact(let session, let model, let t):
                let s = st[session] ?? State()
                let obj: [String: Any] = [
                    "session_id": session, "model": ["id": model, "display_name": model],
                    "cost": ["total_cost_usd": s.cost],
                    "context_window": ["total_input_tokens": 0, "total_output_tokens": 0,
                                       "context_window_size": contextWindowSize,
                                       "used_percentage": NSNull(), "remaining_percentage": NSNull(),
                                       "current_usage": NSNull()] as [String: Any],
                ]
                frames.append(Frame(session: session, time: t + latency, data: json(obj), totalInput: 0, isCompact: true))
            }
        }
        return frames
    }

    private static func json(_ o: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data()
    }

    // MARK: scenarios

    struct Scenario {
        var name: String
        var events: [Event]
        /// Calls counted by the ledger window under test (day-boundary: only the final day).
        var truthFrom: Double = 0
        var frames: [Frame] { UsageSim.render(events) }
        var calls: [Call] { events.compactMap { if case .call(let c) = $0 { return c } else { return nil } } }
        var truthCalls: [Call] { calls.filter { $0.time + latency >= truthFrom } }
    }

    static func iso(_ s: String) -> Double { ISO8601DateFormatter().date(from: s)!.timeIntervalSince1970 }

    static func scenarios() -> [Scenario] {
        let t0 = iso("2026-12-15T10:00:00Z")
        var out: [Scenario] = []

        var a = Script(); a.start("steady")
        for i in 0..<12 { a.turn("steady", at: t0 + Double(i) * 60, new: 1_500 + i * 200, out: 400 + i * 30) }
        out.append(Scenario(name: "steady", events: a.events))

        var b = Script(); b.start("idle")
        for i in 0..<4 { b.turn("idle", at: t0 + Double(i) * 60, new: 2_000, out: 500) }
        for i in 0..<3 { b.turn("idle", at: t0 + 1_800 + Double(i) * 60, new: 2_000, out: 500) } // 30 min idle > TTL
        out.append(Scenario(name: "idle_resume", events: b.events))

        var c = Script(); c.start("compact")
        for i in 0..<6 { c.turn("compact", at: t0 + Double(i) * 60, new: 6_000, out: 800) }
        c.compact("compact", at: t0 + 400)
        for i in 0..<4 { c.turn("compact", at: t0 + 460 + Double(i) * 60, new: 1_500, out: 400) }
        out.append(Scenario(name: "compact", events: c.events))

        var d = Script(); d.start("clear-1")
        for i in 0..<5 { d.turn("clear-1", at: t0 + Double(i) * 60, new: 3_000, out: 600) }
        d.start("clear-2")
        for i in 0..<5 { d.turn("clear-2", at: t0 + 400 + Double(i) * 60, new: 1_800, out: 450) }
        out.append(Scenario(name: "clear", events: d.events))

        var e = Script(); e.start("conc-a"); e.start("conc-b", model: "claude-sonnet-5-5")
        for i in 0..<6 {
            e.turn("conc-a", at: t0 + Double(i) * 90, new: 2_500, out: 500)
            e.turn("conc-b", at: t0 + Double(i) * 90 + 45, new: 900 + i * 100, out: 250)
        }
        out.append(Scenario(name: "concurrent", events: e.events))

        // Day boundary (UTC): three turns on 15 Dec, two on 16 Dec (truth counts only the 16th), all within the TTL of each other.
        let mid = iso("2026-12-16T00:00:00Z")
        var f = Script(); f.start("day")
        for (i, dt) in [-420.0, -240, -60, 120, 300].enumerated() {
            f.turn("day", at: mid + dt, new: 2_200, out: 450 + i * 20)
        }
        out.append(Scenario(name: "day_boundary", events: f.events, truthFrom: mid))

        var g = Script(); g.start("switch")
        for i in 0..<4 { g.turn("switch", at: t0 + Double(i) * 60, new: 4_000, out: 600) }
        g.switchModel("switch", to: "claude-sonnet-5-5")
        for i in 0..<4 { g.turn("switch", at: t0 + 300 + Double(i) * 60, new: 1_000, out: 300) }
        out.append(Scenario(name: "model_switch", events: g.events))

        // Sparse refresh: the status line fires only after every 3rd request (e.g. a busy tool loop or a
        // coalesced watcher). The two calls in between are never seen as snapshots; only the request
        // counter, cost and cache totals in the next snapshot reveal them.
        var h = Script(); h.start("sparse")
        for i in 0..<12 { h.turn("sparse", at: t0 + Double(i) * 45, new: 1_800 + i * 150, out: 350 + i * 25) }
        let sparse = h.events.enumerated().map { i, e -> Event in
            guard case .call(var c) = e else { return e }
            c.silent = i % 3 != 2
            return .call(c)
        }
        out.append(Scenario(name: "sparse", events: sparse))
        return out
    }

    // MARK: ground truth

    struct Truth {
        var tokens: Int
        var cost: Double
        var cacheHitRatio: Double      // 0...1
        var finalContextFillPercent: Double
    }

    static func truth(_ s: Scenario) -> Truth {
        let calls = s.truthCalls
        let tokens = calls.reduce(0) { $0 + $1.processed }
        let cost = calls.reduce(0.0) { $0 + $1.cost }
        let read = calls.reduce(0) { $0 + $1.cacheRead }
        let prompt = calls.reduce(0) { $0 + $1.promptTokens }
        // Final fill: the last call's prompt size / window (for multi-session scenarios, the last call overall).
        let last = s.calls.last
        let fill = last.map { Double($0.promptTokens) / Double(contextWindowSize) * 100 } ?? 0
        return Truth(tokens: tokens, cost: cost, cacheHitRatio: prompt == 0 ? 0 : Double(read) / Double(prompt),
                     finalContextFillPercent: fill)
    }

    // MARK: transcripts (opt-in real data)

    /// Reads Claude Code transcript .jsonl files and returns Calls (deduped by message.id, last line wins).
    /// Only aggregate numbers derived from this may be recorded; nothing is copied or kept.
    static func callsFromTranscripts(directory: String) -> [Call] {
        let fm = FileManager.default
        guard let en = fm.enumerator(atPath: directory) else { return [] }
        var files: [String] = []
        for case let p as String in en where p.hasSuffix(".jsonl") { files.append(p) }
        files.sort()
        var calls: [Call] = []
        let fmt = ISO8601DateFormatter(); fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fmt2 = ISO8601DateFormatter()
        for p in files {
            guard let text = try? String(contentsOfFile: (directory as NSString).appendingPathComponent(p), encoding: .utf8) else { continue }
            var byId: [String: Int] = [:]
            var local: [Call] = []
            var seenAny: Set<String> = []
            for line in text.split(separator: "\n") {
                guard let d = line.data(using: .utf8),
                      let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      o["type"] as? String == "assistant",
                      let m = o["message"] as? [String: Any], let id = m["id"] as? String,
                      let u = m["usage"] as? [String: Any] else { continue }
                let sess = (o["sessionId"] as? String) ?? p
                let ts: Double? = (o["timestamp"] as? String).flatMap { fmt.date(from: $0) ?? fmt2.date(from: $0) }?.timeIntervalSince1970
                guard let ts else { continue }   // no timestamp: cannot be placed in a day, skip
                func n(_ k: String) -> Int { (u[k] as? NSNumber)?.intValue ?? 0 }
                let read = n("cache_read_input_tokens")
                let kind: Kind = !seenAny.contains(sess) ? .first : (read == 0 ? .ttlMiss : .normal)
                let call = Call(session: sess, model: (m["model"] as? String) ?? "unknown", time: ts,
                                input: n("input_tokens"), cacheCreation: n("cache_creation_input_tokens"),
                                cacheRead: read, output: n("output_tokens"), kind: kind)
                if let i = byId[id] { local[i].output = call.output; local[i].input = call.input
                    local[i].cacheCreation = call.cacheCreation; local[i].cacheRead = call.cacheRead
                } else { byId[id] = local.count; local.append(call); seenAny.insert(sess) }
            }
            calls += local
        }
        return calls
    }
}

import XCTest
@testable import ManagerKit

// MARK: - Adapter

/// What the agent was told, parsed from one injection.
enum ChannelToldOp: Equatable {
    case post(author: String, text: String)
    case claim(author: String, path: String)
    case release(author: String, path: String)
    case releaseAll(author: String)
}

/// Runs a scripted session through the channel injection path and parses what it injected.
///
/// The ONLY place to update when the feature lands. Everything below this enum (scenarios,
/// ground truth, metrics) must stay unchanged across before/after. Baseline wraps today's
/// `ChannelHooks.postTool` against a throwaway repo, with injected identity/isAlive/repoFor
/// closures (no real repos, no real processes), and parses today's line format.
enum ChannelEvalSubject {
    static let now = 5000.0
    static let session = "s-me"
    static let me = ChannelAuthor(name: "me", session: "s-me", pid: 1, start: 1)

    /// One entry per tool call, in order: the text injected after that call (nil = nothing).
    /// Index 0 is the first call of the session (the briefing).
    static func run(_ steps: [ChannelEvalStep]) throws -> [String?] {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("chev-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/wt", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/common", withIntermediateDirectories: true)
        let repo = ChannelRepo(commonDir: root + "/common", toplevel: Channel.canonical(root + "/wt"))
        let input = try JSONSerialization.data(withJSONObject: ["session_id": session, "cwd": root + "/wt"])
        var out: [String?] = []
        for step in steps {
            switch step {
            case .event(let e):
                try repo.log.append(e)
            case .call:
                let data = ChannelHooks.postTool(input, isAlive: { _ in true }, identity: { _ in me },
                                                 repoFor: { _ in repo }, now: now)
                out.append(data.flatMap(context))
            }
        }
        return out
    }

    private static func context(_ data: Data) -> String? {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let h = o["hookSpecificOutput"] as? [String: Any] else { return nil }
        return h["additionalContext"] as? String
    }

    /// Parses an injection (briefing or event batch) into what it tells the agent.
    static func interpret(_ text: String) -> [ChannelToldOp] {
        var ops: [ChannelToldOp] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init) {
            if line.hasPrefix("Current claims: ") {
                for item in line.dropFirst("Current claims: ".count).components(separatedBy: ", ") {
                    guard let r = item.range(of: " (", options: .backwards), item.hasSuffix(")") else { continue }
                    ops.append(.claim(author: String(item[r.upperBound..<item.index(before: item.endIndex)]),
                                      path: String(item[..<r.lowerBound])))
                }
                continue
            }
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let body = line[line.index(close, offsetBy: 2)...]
            guard let sp = body.firstIndex(of: " ") else { continue }
            let first = String(body[..<sp]), rest = String(body[body.index(after: sp)...])
            if first.hasSuffix(":") {
                ops.append(.post(author: String(first.dropLast()), text: rest))
            } else if rest.hasPrefix("claimed ") {
                let list = rest.dropFirst("claimed ".count).components(separatedBy: " — ")[0]
                for p in list.components(separatedBy: ", ") { ops.append(.claim(author: first, path: p)) }
            } else if rest.hasPrefix("released ") {
                let list = String(rest.dropFirst("released ".count))
                if list == "all their claims" { ops.append(.releaseAll(author: first)) }
                else { for p in list.components(separatedBy: ", ") { ops.append(.release(author: first, path: p)) } }
            }
        }
        return ops
    }
}

// MARK: - Scenario script and ground truth (renderer-independent)

enum ChannelEvalStep {
    case call
    case event(ChannelEvent)
}

struct ChannelEvalClaim: Hashable { var author: String; var path: String }

struct ChannelEvalScenario {
    var name: String
    var steps: [ChannelEvalStep]

    var callCount: Int { steps.reduce(0) { if case .call = $1 { return $0 + 1 } else { return $0 } } }

    /// Posts by others written after the first call (history before it is not delivered).
    var truthPosts: [String] {
        var seenCall = false, out: [String] = []
        for s in steps {
            switch s {
            case .call: seenCall = true
            case .event(let e):
                if seenCall, e.kind == .post, e.author.name != ChannelEvalSubject.me.name { out.append(e.text ?? "") }
            }
        }
        return out
    }

    /// Active claims held by others as of each tool call (events written before that call).
    var truthClaimsPerCall: [Set<ChannelEvalClaim>] {
        var held = Set<ChannelEvalClaim>(), out: [Set<ChannelEvalClaim>] = []
        for s in steps {
            switch s {
            case .call: out.append(held)
            case .event(let e):
                guard e.author.name != ChannelEvalSubject.me.name else { continue }
                switch e.kind {
                case .post: break
                case .claim: for p in e.paths ?? [] { held.insert(.init(author: e.author.name, path: p)) }
                case .release:
                    let ps = e.paths ?? []
                    held = held.filter { !($0.author == e.author.name && (ps.isEmpty || ps.contains($0.path))) }
                }
            }
        }
        return out
    }
}

struct ChannelEvalBuilder {
    static let alpha = ChannelAuthor(name: "alpha", session: "s-alpha", pid: 100, start: 1)
    static let beta = ChannelAuthor(name: "beta", session: "s-beta", pid: 200, start: 1)
    static let gamma = ChannelAuthor(name: "gamma", session: "s-gamma", pid: 300, start: 1)
    static let me = ChannelEvalSubject.me

    var steps: [ChannelEvalStep] = []
    private var ts = 1000.0

    mutating func call(_ n: Int = 1) { for _ in 0..<n { steps.append(.call) } }
    mutating func post(_ a: ChannelAuthor, _ text: String) { add(.post, a, text, nil) }
    mutating func claim(_ a: ChannelAuthor, _ paths: [String], note: String? = nil) { add(.claim, a, note, paths) }
    mutating func release(_ a: ChannelAuthor, _ paths: [String]) { add(.release, a, nil, paths) }
    private mutating func add(_ k: ChannelEvent.Kind, _ a: ChannelAuthor, _ t: String?, _ p: [String]?) {
        ts += 1
        steps.append(.event(ChannelEvent(ts: ts, kind: k, author: a, text: t, paths: p)))
    }
}

enum ChannelEvalScenarios {
    typealias B = ChannelEvalBuilder

    static var all: [ChannelEvalScenario] { [quiet, normal, churn, burst, longPosts, session50] }

    static var quiet: ChannelEvalScenario {
        var b = B(); b.call(10)
        return .init(name: "quiet", steps: b.steps)
    }

    static var normal: ChannelEvalScenario {
        var b = B()
        b.claim(B.beta, ["src/a.swift"], note: "tidy a")
        b.call()
        b.post(B.beta, "starting on the parser tests"); b.post(B.alpha, "does anyone own the build script?")
        b.call()
        b.post(B.beta, "build script is free"); b.claim(B.gamma, ["src/b.swift"], note: "wire up b")
        b.call()
        b.post(B.me, "OWN-MARKER-1 my own note"); b.call()
        b.release(B.beta, ["src/a.swift"]); b.call(2)
        return .init(name: "normal", steps: b.steps)
    }

    static var churn: ChannelEvalScenario {
        var b = B(); b.call()
        // Claim then release of the same path inside one batch.
        b.claim(B.beta, ["src/a.swift"], note: "quick look"); b.release(B.beta, ["src/a.swift"])
        // Repeated claims of the same path.
        b.claim(B.gamma, ["src/c.swift"]); b.claim(B.gamma, ["src/c.swift"], note: "still mine")
        b.claim(B.gamma, ["src/c.swift"])
        b.call(2)
        b.release(B.gamma, ["src/c.swift"]); b.call()
        // A second round: claim/release across separate batches.
        b.claim(B.beta, ["src/d.swift"]); b.call(); b.release(B.beta, ["src/d.swift"]); b.call()
        return .init(name: "churn", steps: b.steps)
    }

    static var burst: ChannelEvalScenario {
        var b = B(); b.call()
        for i in 0..<30 {
            if i % 2 == 0 { b.post(B.alpha, "burst-post-\(i);") }
            else { b.claim(B.alpha, ["src/burst\(i).swift"], note: "burst \(i)") }
        }
        b.call(2)
        return .init(name: "burst", steps: b.steps)
    }

    /// A deterministic post of exactly `Channel.maxTextLength` characters, starting with `tag`.
    static func longText(_ tag: String) -> String {
        let words = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel"]
        var s = tag + " "
        var i = 0
        while s.count < Channel.maxTextLength { s += words[i % words.count] + " "; i += 1 }
        return String(s.prefix(Channel.maxTextLength - 1)) + "z"
    }

    static var longPosts: ChannelEvalScenario {
        var b = B(); b.call()
        b.post(B.beta, longText("LONG-1")); b.post(B.alpha, longText("LONG-2")); b.call()
        b.post(B.beta, longText("LONG-3")); b.call()
        b.post(B.gamma, longText("LONG-4")); b.post(B.gamma, longText("LONG-5")); b.call(2)
        return .init(name: "long_posts", steps: b.steps)
    }

    static var session50: ChannelEvalScenario {
        var b = B(); b.call()
        for i in 1..<50 {
            if i % 4 == 0 { b.post(B.alpha, "s50-alpha-note-\(i);") }
            if i % 7 == 0 { b.claim(B.alpha, ["src/f\(i).swift"], note: "working on f\(i)") }
            if i % 14 == 0 { b.release(B.alpha, ["src/f\(i - 7).swift"]) }
            if i % 9 == 0 { b.post(B.beta, "s50-beta-note-\(i);") }
            if i % 13 == 0 { b.post(B.me, "OWN-MARKER-\(i)") }
            b.call()
        }
        return .init(name: "session50", steps: b.steps)
    }
}

// MARK: - Suite

final class ChannelEvalTests: EvalCase {
    func testQuiet() throws { try evaluate(ChannelEvalScenarios.quiet) }
    func testNormal() throws { try evaluate(ChannelEvalScenarios.normal) }
    func testChurn() throws { try evaluate(ChannelEvalScenarios.churn) }
    func testBurst() throws { try evaluate(ChannelEvalScenarios.burst) }
    func testLongPosts() throws { try evaluate(ChannelEvalScenarios.longPosts) }
    func testSession50() throws { try evaluate(ChannelEvalScenarios.session50) }

    private func evaluate(_ sc: ChannelEvalScenario) throws {
        let injections = try ChannelEvalSubject.run(sc.steps)
        XCTAssertEqual(injections.count, sc.callCount)

        // Invariants that hold before and after any tightening.
        XCTAssertEqual(injections, try ChannelEvalSubject.run(sc.steps), "\(sc.name): deterministic")
        XCTAssertFalse(injections.compactMap { $0 }.contains { $0.contains("OWN-MARKER") },
                       "\(sc.name): the agent's own events are never injected")
        if sc.name == "quiet" {
            XCTAssertNotNil(injections.first ?? nil, "briefing arrives on the first call")
            XCTAssertTrue(injections.dropFirst().allSatisfy { $0 == nil }, "quiet: nothing but the briefing")
        }

        let n = injections.count
        let n0 = sc.name
        let all = injections.compactMap { $0 }
        let briefing = injections.first.flatMap { $0 } ?? ""
        let totalChars = all.reduce(0) { $0 + $1.utf8.count }
        let totalTokens = all.reduce(0.0) { $0 + Self.approxTokens($1) }
        // Each injection stays in context and is re-read on every later turn.
        var carry = 0.0
        for (i, t) in injections.enumerated() { if let t { carry += Self.approxTokens(t) * Double(n - 1 - i) } }

        // Posts: fraction of ground-truth posts whose full text reached the agent. Scenario post texts
        // are prefix-free (numbered ones end in ";"), so plain containment is format-agnostic and exact.
        let lines = all.joined(separator: "\n").components(separatedBy: "\n")
        let truthPosts = sc.truthPosts
        let delivered = truthPosts.filter { t in lines.contains { $0.contains(t) } }.count
        let postsRatio = truthPosts.isEmpty ? 1 : Double(delivered) / Double(truthPosts.count)

        // Claim state: what the agent believes after each call vs truth.
        var told = Set<ChannelEvalClaim>(), matches = 0, redundant = 0
        let truth = sc.truthClaimsPerCall
        for (i, t) in injections.enumerated() {
            let ops = t.map(ChannelEvalSubject.interpret) ?? []
            for op in ops {
                switch op {
                case .post: break
                case .claim(let a, let p): told.insert(.init(author: a, path: p))
                case .release(let a, let p): told.remove(.init(author: a, path: p))
                case .releaseAll(let a): told = told.filter { $0.author != a }
                }
            }
            if told == truth[i] { matches += 1 }
            if i > 0 { redundant += Self.redundantLines(ops) }
        }

        record("\(n0).injected.chars", Double(totalChars), unit: "chars", better: .lower,
               note: "All text injected over the session (briefing + events).")
        record("\(n0).injected.tokens", totalTokens, unit: "tokens", better: .lower,
               note: "Approx tokens injected over the session.")
        record("\(n0).briefing.chars", Double(briefing.utf8.count), unit: "chars", better: .lower,
               note: "One-time briefing injected on the first tool call.")
        record("\(n0).briefing.tokens", Self.approxTokens(briefing), unit: "tokens", better: .lower,
               note: "Approx tokens of the one-time briefing.")
        record("\(n0).carry.tokens", carry, unit: "tokens", better: .lower,
               note: "Sum of injection tokens x later tool calls (context is re-read every turn).")
        record("\(n0).posts_delivered_ratio", postsRatio, unit: "ratio", better: .higher, truth: 1,
               note: "Fraction of other agents' posts whose text reached the agent.")
        record("\(n0).claim_state_accuracy", Double(matches) / Double(n), unit: "ratio", better: .higher, truth: 1,
               note: "Fraction of tool calls where the agent's believed claims equal the true claims.")
        record("\(n0).redundant_lines", Double(redundant), unit: "count", better: .lower, truth: 0,
               note: "Per injection: claim+release of one path both delivered, plus duplicate claims.")
    }

    /// Within one injection: paths both claimed and released by the same author, plus repeats of a claim.
    private static func redundantLines(_ ops: [ChannelToldOp]) -> Int {
        var claimed: [ChannelEvalClaim: Int] = [:], released = Set<ChannelEvalClaim>()
        for op in ops {
            switch op {
            case .claim(let a, let p): claimed[.init(author: a, path: p), default: 0] += 1
            case .release(let a, let p): released.insert(.init(author: a, path: p))
            default: break
            }
        }
        let dups = claimed.values.reduce(0) { $0 + max(0, $1 - 1) }
        let pairs = claimed.keys.filter { released.contains($0) }.count
        return dups + pairs
    }
}

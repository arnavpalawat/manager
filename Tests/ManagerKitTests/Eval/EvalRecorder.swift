import Foundation
import XCTest

/// Before/after evaluation of the token-usage work (see bench/eval/README.md).
///
/// Eval tests *measure*: they record how far Manager's behaviour is from ground truth, so the
/// same suite run before and after a change shows the delta. They assert only invariants that
/// must hold on both sides of a change (e.g. "no channel information is lost"), never a target
/// value, so the baseline run passes too.
///
/// With `MANAGER_EVAL_OUT` set (by `make eval`), each suite's metrics are written to
/// `$MANAGER_EVAL_OUT/<suite>.json`; otherwise they are only printed.
struct EvalMetric: Codable, Equatable {
    enum Better: String, Codable { case lower, higher, equal }

    /// Stable id, e.g. "ledger.tokens.relative_error". Compared across runs by (suite, name).
    var name: String
    var value: Double
    /// "tokens", "chars", "%", "count", "ratio", "usd", …
    var unit: String
    /// Which direction is an improvement. `.equal`: should match `truth` exactly.
    var better: Better
    /// Ground truth for this metric, when one exists.
    var truth: Double?
    /// One line on what is being measured.
    var note: String?
}

struct EvalSuiteReport: Codable {
    var label: String
    var commit: String?
    var suite: String
    var metrics: [EvalMetric]
}

final class EvalRecorder {
    static let shared = EvalRecorder()
    private let lock = NSLock()
    private var suites: [String: [EvalMetric]] = [:]
    let env = ProcessInfo.processInfo.environment

    /// Records (or replaces, by name) a metric and rewrites that suite's file.
    func record(_ m: EvalMetric, suite: String) {
        lock.lock(); defer { lock.unlock() }
        var list = suites[suite] ?? []
        list.removeAll { $0.name == m.name }
        list.append(m)
        list.sort { $0.name < $1.name }
        suites[suite] = list
        let truth = m.truth.map { " (truth \(Self.fmt($0)))" } ?? ""
        print("EVAL \(suite) \(m.name) = \(Self.fmt(m.value)) \(m.unit)\(truth)")
        write(suite, list)
    }

    private func write(_ suite: String, _ metrics: [EvalMetric]) {
        guard let out = env["MANAGER_EVAL_OUT"], !out.isEmpty else { return }
        let report = EvalSuiteReport(label: env["MANAGER_EVAL_LABEL"] ?? "unlabeled",
                                     commit: env["MANAGER_EVAL_COMMIT"], suite: suite, metrics: metrics)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
            try enc.encode(report).write(to: URL(fileURLWithPath: out).appendingPathComponent(suite + ".json"),
                                         options: .atomic)
        } catch {
            XCTFail("eval: couldn't write \(suite).json: \(error)")
        }
    }

    static func fmt(_ v: Double) -> String {
        v == v.rounded() && abs(v) < 1e15 ? String(Int(v)) : String(format: "%.4g", v)
    }
}

/// Base class for eval suites. Name subclasses `…EvalTests` so `make eval` (`--filter Eval`) finds them.
class EvalCase: XCTestCase {
    /// Suite id used in reports: the class name without the "EvalTests" suffix.
    var suite: String {
        let n = String(describing: type(of: self))
        return n.hasSuffix("EvalTests") ? String(n.dropLast("EvalTests".count)) : n
    }

    func record(_ name: String, _ value: Double, unit: String, better: EvalMetric.Better,
                truth: Double? = nil, note: String? = nil) {
        EvalRecorder.shared.record(EvalMetric(name: name, value: value, unit: unit, better: better,
                                              truth: truth, note: note), suite: suite)
    }

    /// |measured − truth| / truth, as a percentage (0 when both are 0).
    static func relativeErrorPercent(_ measured: Double, truth: Double) -> Double {
        truth == 0 ? (measured == 0 ? 0 : 100) : abs(measured - truth) / abs(truth) * 100
    }

    /// Rough token estimate for text injected into a model's context (~4 chars/token).
    static func approxTokens(_ text: String) -> Double { (Double(text.utf8.count) / 4).rounded(.up) }
}

import XCTest
@testable import ManagerKit

final class ChangeAttributorTests: XCTestCase {
    let root = "/repo"
    let t1 = UUID(), t2 = UUID()
    let t0 = Date(timeIntervalSinceReferenceDate: 1_000)
    func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    func busy(_ id: PaneID, _ from: TimeInterval, _ to: TimeInterval, cwd: String = "/repo") -> TerminalActivity {
        TerminalActivity(paneID: id, busyWindows: [at(from)...at(to)], cwds: [cwd])
    }
    func running(_ id: PaneID, since: TimeInterval, cwd: String = "/repo/sub") -> TerminalActivity {
        TerminalActivity(paneID: id, openBusySince: at(since), cwds: ["/elsewhere", cwd])
    }
    func idle(_ id: PaneID) -> TerminalActivity { TerminalActivity(paneID: id, cwds: ["/repo"]) }
    func mod(_ p: String) -> PathChange { PathChange(path: p, kind: .modified) }

    func testSingleBusyTerminalOwnsChange() {
        var a = ChangeAttributor(repoRoot: root, baseline: [])
        a.observe(paths: ["/repo/a.txt"], at: at(5), activity: [running(t1, since: 0), idle(t2)])
        a.reconcile(status: [mod("a.txt")], cutoff: at(6))
        XCTAssertEqual(a.records["a.txt"]?.owners, [t1])
        XCTAssertEqual(a.grouped(order: [t1, t2]).map(\.key), [.terminal(t1)])
        XCTAssertEqual(a.timeline.map(\.attribution), [.terminal(t1)])
    }

    func testTwoBusyTerminalsIsAmbiguous() {
        var a = ChangeAttributor(repoRoot: root, baseline: [])
        a.observe(paths: ["/repo/b.txt"], at: at(5), activity: [running(t1, since: 0), running(t2, since: 1)])
        a.reconcile(status: [mod("b.txt")], cutoff: at(6))
        XCTAssertEqual(a.records["b.txt"]?.suspects, [t1, t2])
        XCTAssertEqual(a.records["b.txt"]?.owners, [])
        XCTAssertEqual(a.grouped(order: [t1, t2]).map(\.key), [.ambiguous])
    }

    func testNoBusyTerminalIsExternal() {
        var a = ChangeAttributor(repoRoot: root, baseline: [])
        a.observe(paths: ["/repo/c.txt"], at: at(5), activity: [idle(t1)])
        a.reconcile(status: [mod("c.txt")], cutoff: at(6))
        XCTAssertEqual(a.records["c.txt"]?.external, true)
        XCTAssertEqual(a.grouped(order: [t1]).map(\.key), [.external])
    }

    func testBusyOutsideRepoIsNotACandidate() {
        var a = ChangeAttributor(repoRoot: root, baseline: [])
        // "/repository" shares a string prefix with "/repo" but is a different directory.
        a.observe(paths: ["/repo/c.txt"], at: at(5), activity: [busy(t1, 0, 10, cwd: "/repository")])
        a.reconcile(status: [mod("c.txt")], cutoff: at(6))
        XCTAssertEqual(a.records["c.txt"]?.external, true)
    }

    func testGraceBoundary() {
        var a = ChangeAttributor(repoRoot: root, baseline: [])
        let act = [busy(t1, 10, 20)]
        a.observe(paths: ["/repo/in-before.txt"], at: at(9.0), activity: act)
        a.observe(paths: ["/repo/in-after.txt"], at: at(21.0), activity: act)
        a.observe(paths: ["/repo/out.txt"], at: at(21.5), activity: act)
        a.reconcile(status: [mod("in-before.txt"), mod("in-after.txt"), mod("out.txt")], cutoff: at(30))
        XCTAssertEqual(a.records["in-before.txt"]?.owners, [t1])
        XCTAssertEqual(a.records["in-after.txt"]?.owners, [t1])
        XCTAssertEqual(a.records["out.txt"]?.external, true)
    }

    func testBaselineIsPreexistingUntilTouched() {
        var a = ChangeAttributor(repoRoot: root, baseline: [mod("old.txt"), mod("other.txt")])
        XCTAssertEqual(a.grouped(order: []).map(\.key), [.unobserved])
        a.observe(paths: ["/repo/old.txt"], at: at(5), activity: [running(t1, since: 0)])
        a.reconcile(status: [mod("old.txt"), mod("other.txt")], cutoff: at(6))
        XCTAssertEqual(Set(a.baseline.keys), ["other.txt"])
        XCTAssertEqual(a.grouped(order: [t1]).map(\.key), [.terminal(t1), .unobserved])
    }

    func testDirtyFileWithoutObservedWriteIsUnobserved() {
        var a = ChangeAttributor(repoRoot: root, baseline: [])
        a.reconcile(status: [mod("missed.txt")], cutoff: at(1)) // event lost or before watching
        XCTAssertEqual(a.grouped(order: []).map(\.key), [.unobserved])
        a.observe(paths: ["/repo/missed.txt"], at: at(5), activity: [running(t1, since: 0)])
        a.reconcile(status: [mod("missed.txt")], cutoff: at(6))
        XCTAssertEqual(a.grouped(order: [t1]).map(\.key), [.terminal(t1)])
    }

    func testReconcileToCleanDropsRecordButKeepsTimeline() {
        var a = ChangeAttributor(repoRoot: root, baseline: [mod("pre.txt")])
        a.observe(paths: ["/repo/a.txt"], at: at(5), activity: [running(t1, since: 0)])
        a.reconcile(status: [mod("a.txt"), mod("pre.txt")], cutoff: at(6))
        a.reconcile(status: [], cutoff: at(7)) // e.g. after `git commit -a`
        XCTAssertTrue(a.records.isEmpty)
        XCTAssertTrue(a.baseline.isEmpty)
        XCTAssertEqual(a.timeline.count, 1)
    }

    func testObservationsAfterCutoffWaitForNextRun() {
        var a = ChangeAttributor(repoRoot: root, baseline: [])
        a.observe(paths: ["/repo/late.txt"], at: at(10), activity: [running(t1, since: 0)])
        a.reconcile(status: [], cutoff: at(9)) // status started before the write
        XCTAssertNil(a.records["late.txt"])
        a.reconcile(status: [mod("late.txt")], cutoff: at(11))
        XCTAssertEqual(a.records["late.txt"]?.owners, [t1])
    }

    func testIgnoresGitDirOutsideRootAndUnlistedPaths() {
        var a = ChangeAttributor(repoRoot: root, baseline: [])
        a.observe(paths: ["/repo/.git/index", "/other/x.txt", "/repo/.swp~", "/repo"],
                  at: at(5), activity: [running(t1, since: 0)])
        a.reconcile(status: [], cutoff: at(6))
        XCTAssertTrue(a.records.isEmpty)
        XCTAssertTrue(a.timeline.isEmpty)
    }

    func testBurstCollapsesAndDistinctOwnersAccumulate() {
        var a = ChangeAttributor(repoRoot: root, baseline: [])
        for s in [5.0, 5.1, 5.2] {
            a.observe(paths: ["/repo/a.txt"], at: at(s), activity: [running(t1, since: 0)])
        }
        a.observe(paths: ["/repo/a.txt"], at: at(30), activity: [running(t2, since: 29)])
        a.reconcile(status: [mod("a.txt")], cutoff: at(31))
        XCTAssertEqual(a.records["a.txt"]?.owners, [t1, t2])
        XCTAssertEqual(a.timeline.map(\.attribution), [.terminal(t1), .terminal(t2)])
        XCTAssertEqual(a.grouped(order: [t2, t1]).map(\.key), [.terminal(t2), .terminal(t1)])
    }

    func testClosedPaneGroupsSortAfterKnownOnes() {
        var a = ChangeAttributor(repoRoot: root, baseline: [])
        a.observe(paths: ["/repo/a.txt"], at: at(5), activity: [running(t1, since: 0)])
        a.observe(paths: ["/repo/b.txt"], at: at(8), activity: [running(t2, since: 6)])
        a.reconcile(status: [mod("a.txt"), mod("b.txt")], cutoff: at(9))
        // t1 closed: not in order, so it follows t2.
        XCTAssertEqual(a.grouped(order: [t2]).map(\.key), [.terminal(t2), .terminal(t1)])
    }

    func testTimelineCap() {
        var a = ChangeAttributor(repoRoot: root, baseline: [])
        a.timelineCap = 3
        let paths = (0..<5).map { "f\($0)" }
        for (i, p) in paths.enumerated() {
            a.observe(paths: ["/repo/\(p)"], at: at(Double(i)), activity: [])
        }
        a.reconcile(status: paths.map(mod), cutoff: at(10))
        XCTAssertEqual(a.timeline.map(\.path), ["f2", "f3", "f4"])
    }
}

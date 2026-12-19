import XCTest
@testable import ManagerKit

final class GitGraphTests: XCTestCase {
    typealias E = GraphRow.Edge

    func testDecorationParsing() {
        let refs = GitRef.parseDecoration(
            "HEAD -> refs/heads/main, refs/remotes/origin/main, refs/remotes/origin/HEAD, tag: refs/tags/v1.0, refs/stash")
        XCTAssertEqual(refs, [
            GitRef(name: "main", kind: .localBranch, isHead: true),
            GitRef(name: "origin/main", kind: .remoteBranch),
            GitRef(name: "v1.0", kind: .tag),
        ])
        XCTAssertEqual(GitRef.parseDecoration("HEAD, refs/heads/feat/x"), [
            GitRef(name: "HEAD", kind: .head, isHead: true),
            GitRef(name: "feat/x", kind: .localBranch),
        ])
        XCTAssertEqual(GitRef.parseDecoration(""), [])
    }

    func testGraphLogParsing() {
        let us = GitRepo.unitSep, rs = GitRepo.recordSep
        let text = "aaa\(us)bbb ccc\(us)HEAD -> refs/heads/main\(us)Merge x\(us)now\(us)Ada\(rs)\n"
                 + "bbb\(us)\(us)\(us)Root\(us)1 day ago\(us)Bob\(rs)\n"
        let c = GitRepo.parseGraph(text)
        XCTAssertEqual(c.count, 2)
        XCTAssertEqual(c[0].parents, ["bbb", "ccc"])
        XCTAssertEqual(c[0].refs, [GitRef(name: "main", kind: .localBranch, isHead: true)])
        XCTAssertEqual(c[1].parents, [])
        XCTAssertEqual(c[1].refs, [])
    }

    func testLinearHistoryStaysInOneLane() {
        let rows = GraphLayout.layout([("c", ["b"]), ("b", ["a"]), ("a", [])])
        XCTAssertEqual(rows.map(\.column), [0, 0, 0])
        XCTAssertEqual(Set(rows.map(\.color)), [0])
        XCTAssertEqual(rows[0].incoming, [])
        XCTAssertEqual(rows[1].incoming, [E(lane: 0, color: 0)])
        XCTAssertEqual(rows[2].outgoing, [])
        XCTAssertTrue(rows.allSatisfy { $0.passing.isEmpty && $0.width == 1 })
    }

    ///   m        merge of b2 into main
    ///   |\
    ///   | b2
    ///   a2 |     main moves on while the branch runs alongside
    ///   | b1
    ///   |/
    ///   a1
    func testBranchAndMerge() {
        let rows = GraphLayout.layout([
            ("m", ["a2", "b2"]), ("b2", ["b1"]), ("a2", ["a1"]), ("b1", ["a1"]), ("a1", []),
        ])
        XCTAssertEqual(rows.map(\.column), [0, 1, 0, 1, 0])
        XCTAssertEqual(rows[0].outgoing, [E(lane: 0, color: 0), E(lane: 1, color: 1)])
        XCTAssertEqual(rows[1].passing, [E(lane: 0, color: 0)])
        XCTAssertEqual(rows[2].passing, [E(lane: 1, color: 1)])
        // b1's first parent a1 is already awaited in lane 0, so lane 1 bends into it.
        XCTAssertEqual(rows[3].outgoing, [E(lane: 0, color: 0)])
        XCTAssertEqual(rows[4].incoming, [E(lane: 0, color: 0)])
        XCTAssertEqual(rows[4].width, 1)
    }

    /// Two branch tips sharing a parent converge into one node.
    func testTwoChildrenConverge() {
        let rows = GraphLayout.layout([("x", ["p"]), ("y", ["p"]), ("p", [])])
        XCTAssertEqual(rows.map(\.column), [0, 1, 0])
        XCTAssertEqual(rows[1].outgoing, [E(lane: 0, color: 0)])
        XCTAssertEqual(rows[1].passing, [])
        XCTAssertEqual(rows[2].incoming, [E(lane: 0, color: 0)])
    }

    /// A freed lane is reused by the next new branch rather than growing the graph.
    func testFreedLaneIsReused() {
        let rows = GraphLayout.layout([
            ("t1", ["a"]), ("t2", ["z"]), ("a", []), ("t3", ["z"]), ("z", []),
        ])
        // t2 sits in lane 1; lane 0 frees after root "a"; t3 then takes lane 0 and bends into z's lane.
        XCTAssertEqual(rows.map(\.column), [0, 1, 0, 0, 1])
        XCTAssertEqual(rows[3].outgoing, [E(lane: 1, color: 1)])
        XCTAssertTrue(rows.allSatisfy { $0.width <= 2 })
    }

    /// A synthetic WIP row on top joins HEAD's lane, even when HEAD is not the newest commit.
    func testWorkInProgressRowLeadsToHead() {
        let rows = GraphLayout.layout([
            ("WIP", ["h"]), ("other", ["base"]), ("h", ["base"]), ("base", []),
        ])
        XCTAssertEqual(rows[0].column, 0)
        XCTAssertEqual(rows[1].column, 1)
        XCTAssertEqual(rows[1].passing, [E(lane: 0, color: 0)])
        XCTAssertEqual(rows[2].column, 0)
        XCTAssertEqual(rows[2].incoming, [E(lane: 0, color: 0)])
    }

    /// End-to-end against a real temporary repository with a merged branch and a tag.
    func testRealRepositoryGraph() throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("gg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let git = { (args: [String]) in
            _ = ProcessRunner.run(ProcessRunner.gitPath, ["-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false"] + args, cwd: root)
        }
        git(["init", "-q", "-b", "trunk"])
        git(["config", "user.email", "t@example.invalid"])
        git(["config", "user.name", "T"])
        git(["commit", "-q", "--allow-empty", "-m", "first"])
        git(["tag", "v1"])
        git(["checkout", "-q", "-b", "side"])
        git(["commit", "-q", "--allow-empty", "-m", "on side"])
        git(["checkout", "-q", "trunk"])
        git(["commit", "-q", "--allow-empty", "-m", "on trunk"])
        git(["merge", "-q", "--no-ff", "--no-edit", "side"])
        try "x".write(toFile: root + "/stash-me.txt", atomically: true, encoding: .utf8)
        git(["stash", "push", "-q", "-u", "-m", "ignored"])

        let commits = GitRepo.graph(root)
        XCTAssertEqual(commits.count, 4, "stash commits must not appear")
        XCTAssertEqual(commits.first?.parents.count, 2)
        XCTAssertEqual(commits.first?.refs, [GitRef(name: "trunk", kind: .localBranch, isHead: true)])
        XCTAssertTrue(commits.contains { $0.refs.contains(GitRef(name: "side", kind: .localBranch)) })
        XCTAssertEqual(commits.last?.refs, [GitRef(name: "v1", kind: .tag)])
        let rows = GraphLayout.layout(commits.map { ($0.hash, $0.parents) })
        XCTAssertEqual(rows.map(\.width).max(), 2)
    }
}

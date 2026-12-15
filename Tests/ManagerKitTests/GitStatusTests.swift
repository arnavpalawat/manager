import XCTest
@testable import ManagerKit

final class GitStatusTests: XCTestCase {
    func z(_ records: [String]) -> Data { Data(records.joined(separator: "\0").utf8 + [0]) }

    func testHeaders() {
        let s = GitStatus.parse(z([
            "# branch.oid 1234abcd",
            "# branch.head main",
            "# branch.upstream origin/main",
            "# branch.ab +3 -2",
        ]))
        XCTAssertEqual(s.branch, "main")
        XCTAssertEqual(s.oid, "1234abcd")
        XCTAssertEqual(s.upstream, "origin/main")
        XCTAssertEqual(s.ahead, 3)
        XCTAssertEqual(s.behind, 2)
        XCTAssertFalse(s.isDirty)
    }

    func testDetachedAndInitial() {
        let s = GitStatus.parse(z(["# branch.oid (initial)", "# branch.head (detached)"]))
        XCTAssertNil(s.branch)
        XCTAssertNil(s.oid)
    }

    func testOrdinaryChangesSplitIntoStagedAndUnstaged() {
        let s = GitStatus.parse(z([
            "1 M. N... 100644 100644 100644 aaa bbb staged.swift",
            "1 .M N... 100644 100644 100644 aaa bbb unstaged.swift",
            "1 MM N... 100644 100644 100644 aaa bbb both.swift",
            "1 A. N... 000000 100644 100644 000 bbb dir/with space.txt",
        ]))
        XCTAssertEqual(s.staged.map(\.path), ["staged.swift", "both.swift", "dir/with space.txt"])
        XCTAssertEqual(s.unstaged.map(\.path), ["unstaged.swift", "both.swift"])
        XCTAssertEqual(s.staged.last?.code, "A")
    }

    func testRenameConsumesOrigPathField() {
        let s = GitStatus.parse(z([
            "2 R. N... 100644 100644 100644 aaa bbb R100 new name.swift",
            "old name.swift",
            "? untracked.txt",
        ]))
        XCTAssertEqual(s.staged, [GitFileChange(path: "new name.swift", origPath: "old name.swift", code: "R")])
        XCTAssertEqual(s.untracked, ["untracked.txt"])
    }

    func testConflictsAndIgnored() {
        let s = GitStatus.parse(z([
            "u UU N... 100644 100644 100644 100644 a b c conflict.swift",
            "! ignored.log",
        ]))
        XCTAssertEqual(s.conflicted, ["conflict.swift"])
        XCTAssertEqual(s.changeCount, 1)
    }

    func testLogParsing() {
        let us = GitRepo.unitSep, rs = GitRepo.recordSep
        let text = "abc1234\(us)Fix bug\(us)2 hours ago\(us)Ada\(rs)\ndef5678\(us)Add x\(us)3 days ago\(us)Bob\(rs)\n"
        XCTAssertEqual(GitRepo.parseLog(text), [
            GitCommit(hash: "abc1234", subject: "Fix bug", relativeDate: "2 hours ago", author: "Ada"),
            GitCommit(hash: "def5678", subject: "Add x", relativeDate: "3 days ago", author: "Bob"),
        ])
    }

    /// End-to-end against a real temporary repository.
    func testRealRepository() throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("gs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let git = { (args: [String]) in _ = ProcessRunner.run(ProcessRunner.gitPath, args, cwd: root) }
        git(["init", "-q", "-b", "trunk"])
        git(["config", "user.email", "t@example.invalid"])
        git(["config", "user.name", "T"])
        try "a".write(toFile: root + "/a.txt", atomically: true, encoding: .utf8)
        git(["add", "a.txt"])
        git(["-c", "commit.gpgsign=false", "commit", "-q", "-m", "first"])
        try "b".write(toFile: root + "/a.txt", atomically: true, encoding: .utf8)
        try "new".write(toFile: root + "/new.txt", atomically: true, encoding: .utf8)

        let resolved = GitRepo.root(for: root)
        XCTAssertNotNil(resolved)
        let s = try XCTUnwrap(GitRepo.status(root))
        XCTAssertEqual(s.branch, "trunk")
        XCTAssertEqual(s.unstaged.map(\.path), ["a.txt"])
        XCTAssertEqual(s.untracked, ["new.txt"])
        XCTAssertEqual(GitRepo.log(root).map(\.subject), ["first"])
        XCTAssertNil(GitRepo.root(for: NSTemporaryDirectory()))
    }
}

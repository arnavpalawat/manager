import XCTest
@testable import ManagerKit

final class PathChangesTests: XCTestCase {
    func z(_ records: [String]) -> Data { Data(records.joined(separator: "\0").utf8 + [0]) }

    func testMergesStagedAndUnstagedPerPath() {
        let s = GitStatus.parse(z([
            "1 MM N... 100644 100644 100644 a b both.swift",
            "1 AD N... 000000 100644 000000 a b added-then-deleted.txt",
            "1 A. N... 000000 100644 100644 a b new.txt",
            "1 .D N... 100644 100644 000000 a b gone.txt",
            "2 R. N... 100644 100644 100644 a b R100 new name.swift", "old name.swift",
            "u UU N... 100644 100644 100644 100644 a b c conflict.swift",
            "? dir/with space.txt",
        ]))
        XCTAssertEqual(s.pathChanges, [
            PathChange(path: "both.swift", kind: .modified),
            PathChange(path: "added-then-deleted.txt", kind: .deleted),
            PathChange(path: "new.txt", kind: .added),
            PathChange(path: "new name.swift", kind: .renamed(from: "old name.swift")),
            PathChange(path: "gone.txt", kind: .deleted),
            PathChange(path: "conflict.swift", kind: .conflicted),
            PathChange(path: "dir/with space.txt", kind: .untracked),
        ])
    }

    func testCodes() {
        XCTAssertEqual(PathChange(path: "x", kind: .untracked).code, "?")
        XCTAssertEqual(PathChange(path: "x", kind: .renamed(from: "y")).code, "R")
    }

    func testCleanStatusHasNoChanges() {
        XCTAssertEqual(GitStatus.parse(z(["# branch.head main"])).pathChanges, [])
    }
}

import XCTest
@testable import ManagerKit

final class FuzzyMatcherTests: XCTestCase {
    func testSubsequenceRequired() {
        XCTAssertNotNil(FuzzyMatcher.score("tvc", "Sources/TilesViewController.swift"))
        XCTAssertNil(FuzzyMatcher.score("xyz", "Sources/TilesViewController.swift"))
    }

    func testFileNameBeatsDirectory() {
        let ranked = FuzzyMatcher.rank("layout", ["Sources/Layout/Other.swift", "Sources/Kit/LayoutTree.swift"])
        XCTAssertEqual(ranked.first, "Sources/Kit/LayoutTree.swift")
    }

    func testFolderWithSameNameDoesNotStealFileNameMatch() {
        let ranked = FuzzyMatcher.rank("layouttree", [
            "Tests/ManagerKitTests/LayoutTreeTests.swift",
            "Sources/ManagerKit/Layout/LayoutTree.swift",
        ])
        XCTAssertEqual(ranked.first, "Sources/ManagerKit/Layout/LayoutTree.swift")
    }

    func testCamelCaseAbbreviation() {
        let ranked = FuzzyMatcher.rank("tvc", ["src/textview.c", "src/TilesViewController.swift"])
        XCTAssertEqual(ranked.first, "src/TilesViewController.swift")
    }

    func testEmptyQueryReturnsPrefix() {
        XCTAssertEqual(FuzzyMatcher.rank("", ["a", "b", "c"], limit: 2), ["a", "b"])
    }

    func testSpacesIgnored() {
        XCTAssertNotNil(FuzzyMatcher.score("tiles view", "TilesViewController.swift"))
    }

    func testFileIndexUsesGitAndExcludesIgnored() throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("fi-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(atPath: root + "/src", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: root + "/node_modules/x", withIntermediateDirectories: true)
        fm.createFile(atPath: root + "/src/a.ts", contents: Data())
        fm.createFile(atPath: root + "/node_modules/x/b.js", contents: Data())
        try "node_modules/\n".write(toFile: root + "/.gitignore", atomically: true, encoding: .utf8)
        defer { try? fm.removeItem(atPath: root) }
        _ = ProcessRunner.run(ProcessRunner.gitPath, ["init", "-q"], cwd: root)
        XCTAssertEqual(Set(FileIndex.files(under: root)), [".gitignore", "src/a.ts"])
    }

    func testFileIndexFallbackWithoutGit() throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("fi-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(atPath: root + "/src", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: root + "/node_modules", withIntermediateDirectories: true)
        fm.createFile(atPath: root + "/src/a.ts", contents: Data())
        fm.createFile(atPath: root + "/node_modules/b.js", contents: Data())
        defer { try? fm.removeItem(atPath: root) }
        XCTAssertEqual(FileIndex.files(under: root), ["src/a.ts"])
    }
}

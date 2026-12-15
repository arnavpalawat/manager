import XCTest
@testable import ManagerKit

final class DirectoryListerTests: XCTestCase {
    var root: String!

    override func setUpWithError() throws {
        root = (NSTemporaryDirectory() as NSString).appendingPathComponent("dl-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(atPath: root + "/src", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: root + "/node_modules", withIntermediateDirectories: true)
        for f in ["b.txt", "a10.txt", "a2.txt", ".DS_Store", "debug.log"] {
            fm.createFile(atPath: root + "/" + f, contents: Data())
        }
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    func testFoldersFirstNaturalOrderAndHidden() {
        let names = DirectoryLister.list(root).map(\.name)
        XCTAssertEqual(names, ["node_modules", "src", "a2.txt", "a10.txt", "b.txt", "debug.log"])
    }

    func testNonRepoMarksNothingIgnored() {
        XCTAssertFalse(DirectoryLister.list(root).contains { $0.isIgnored })
    }

    func testGitignoreMarksIgnored() throws {
        _ = ProcessRunner.run(ProcessRunner.gitPath, ["init", "-q"], cwd: root)
        try "node_modules/\n*.log\n".write(toFile: root + "/.gitignore", atomically: true, encoding: .utf8)
        let entries = DirectoryLister.list(root)
        let ignored = Set(entries.filter(\.isIgnored).map(\.name))
        XCTAssertEqual(ignored, ["node_modules", "debug.log"])
        XCTAssertFalse(entries.contains { $0.name == ".git" })
    }
}

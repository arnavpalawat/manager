import XCTest
@testable import ManagerKit

final class RepoEventFilterTests: XCTestCase {
    let f = RepoEventFilter(root: "/r/app", ignoredTopLevel: ["node_modules", ".build"])

    func testSourceChangesAreRelevant() {
        XCTAssertTrue(f.isRelevant("/r/app"))
        XCTAssertTrue(f.isRelevant("/r/app/"))
        XCTAssertTrue(f.isRelevant("/r/app/src/"))
        XCTAssertTrue(f.isRelevant("/r/app/.git"))        // index / HEAD changes
        XCTAssertTrue(f.isRelevant("/r/app/.git/refs/heads"))
    }

    func testNoisyGitInternalsIgnored() {
        XCTAssertFalse(f.isRelevant("/r/app/.git/objects/ab"))
        XCTAssertFalse(f.isRelevant("/r/app/.git/logs/refs/heads"))
    }

    func testIgnoredTopLevelDirsIgnored() {
        XCTAssertFalse(f.isRelevant("/r/app/node_modules/react"))
        XCTAssertFalse(f.isRelevant("/r/app/.build/debug"))
        XCTAssertTrue(f.isRelevant("/r/app/src/node_modules")) // only top-level names are filtered
    }

    func testOutsideOrSiblingPathsIgnored() {
        XCTAssertFalse(f.isRelevant("/r/app-other/src"))
        XCTAssertFalse(f.isRelevant("/elsewhere"))
    }

    func testAnyRelevant() {
        XCTAssertFalse(f.anyRelevant(["/r/app/.build/x", "/r/app/.git/objects/1"]))
        XCTAssertTrue(f.anyRelevant(["/r/app/.build/x", "/r/app/README.md"]))
    }
}

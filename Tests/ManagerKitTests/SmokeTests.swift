import XCTest
@testable import ManagerKit

final class SmokeTests: XCTestCase {
    func testVersion() { XCTAssertFalse(ManagerKit.version.isEmpty) }
}

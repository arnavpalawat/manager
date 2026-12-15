import XCTest
@testable import ManagerKit

final class TextMetricsTests: XCTestCase {
    func testWidestLine() {
        XCTAssertEqual(TextMetrics.widestLineColumns(""), 0)
        XCTAssertEqual(TextMetrics.widestLineColumns("ab\nabcd\nabc"), 4)
        XCTAssertEqual(TextMetrics.widestLineColumns("abc\nabcdef"), 6) // last line, no trailing newline
    }

    func testTabsAndNonASCIIOverestimate() {
        XCTAssertEqual(TextMetrics.widestLineColumns("\tx"), 9)
        XCTAssertEqual(TextMetrics.widestLineColumns("日本"), 4)
        XCTAssertEqual(TextMetrics.widestLineColumns("é"), 2)
    }
}

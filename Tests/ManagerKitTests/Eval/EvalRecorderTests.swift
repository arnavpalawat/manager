import XCTest

final class EvalRecorderTests: XCTestCase {
    func testRelativeError() {
        XCTAssertEqual(EvalCase.relativeErrorPercent(90, truth: 100), 10, accuracy: 1e-9)
        XCTAssertEqual(EvalCase.relativeErrorPercent(0, truth: 0), 0)
        XCTAssertEqual(EvalCase.relativeErrorPercent(5, truth: 0), 100)
    }

    func testApproxTokensRoundsUp() {
        XCTAssertEqual(EvalCase.approxTokens(""), 0)
        XCTAssertEqual(EvalCase.approxTokens("abcde"), 2)
    }

    func testReportRoundTrips() throws {
        let r = EvalSuiteReport(label: "before", commit: "abc", suite: "Usage",
                                metrics: [EvalMetric(name: "x", value: 1.5, unit: "%", better: .lower, truth: 0, note: "n")])
        let back = try JSONDecoder().decode(EvalSuiteReport.self, from: JSONEncoder().encode(r))
        XCTAssertEqual(back.metrics, r.metrics)
        XCTAssertEqual(back.label, "before")
    }
}

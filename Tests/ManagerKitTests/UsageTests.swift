import XCTest
@testable import ManagerKit

final class StatusSnapshotTests: XCTestCase {
    /// Shape captured from Claude Code 2.1.332's status line (values synthetic).
    let sample = #"""
    {"session_id":"be5c7caa-d215","model":{"id":"claude-opus-5-5","display_name":"Opus 5.5"},
     "cost":{"total_cost_usd":0.127,"total_duration_ms":6307},
     "context_window":{"total_input_tokens":44092,"total_output_tokens":4,"used_percentage":4},
     "rate_limits":{"five_hour":{"used_percentage":54,"resets_at":1797367800},
                    "seven_day":{"used_percentage":28.4,"resets_at":1797919200}}}
    """#

    func testParsesCapturedShape() throws {
        let s = try XCTUnwrap(StatusSnapshot.parse(Data(sample.utf8)))
        XCTAssertEqual(s.sessionId, "be5c7caa-d215")
        XCTAssertEqual(s.costUSD, 0.127, accuracy: 1e-9)
        XCTAssertEqual(s.tokens, 44096)
        XCTAssertEqual(s.rateLimits?.fiveHour?.usedPercentage, 54)
        XCTAssertEqual(s.rateLimits?.sevenDay?.resetsAt, 1797919200)
    }

    func testMissingOptionalPartsAreTolerated() throws {
        let s = try XCTUnwrap(StatusSnapshot.parse(Data(#"{"session_id":"x"}"#.utf8)))
        XCTAssertEqual(s.costUSD, 0)
        XCTAssertEqual(s.tokens, 0)
        XCTAssertNil(s.rateLimits)
        let partial = try XCTUnwrap(StatusSnapshot.parse(Data(#"{"session_id":"x","rate_limits":{"seven_day":{"used_percentage":3,"resets_at":5}}}"#.utf8)))
        XCTAssertNil(partial.rateLimits?.fiveHour)
        XCTAssertEqual(partial.rateLimits?.sevenDay?.usedPercentage, 3)
    }

    func testGarbageIsRejected() {
        XCTAssertNil(StatusSnapshot.parse(Data("not json".utf8)))
        XCTAssertNil(StatusSnapshot.parse(Data(#"{"cost":{}}"#.utf8))) // no session id
    }
}

final class UsageLedgerTests: XCTestCase {
    let utc: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }()
    func at(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    func testAddsOnlyIncreasesPerSession() {
        var l = UsageLedger()
        let now = at("2026-12-15T10:00:00Z")
        l.record(StatusSnapshot(sessionId: "a", costUSD: 1.0, tokens: 100), now: now, calendar: utc)
        l.record(StatusSnapshot(sessionId: "a", costUSD: 1.5, tokens: 150), now: now, calendar: utc)
        l.record(StatusSnapshot(sessionId: "a", costUSD: 1.5, tokens: 150), now: now, calendar: utc) // repeat
        l.record(StatusSnapshot(sessionId: "b", costUSD: 0.25, tokens: 10), now: now, calendar: utc)
        XCTAssertEqual(l.costUSD, 1.75, accuracy: 1e-9)
        XCTAssertEqual(l.tokens, 160)
    }

    func testCounterRestartCountsInFull() {
        var l = UsageLedger()
        let now = at("2026-12-15T10:00:00Z")
        l.record(StatusSnapshot(sessionId: "a", costUSD: 2.0, tokens: 500), now: now, calendar: utc)
        l.record(StatusSnapshot(sessionId: "a", costUSD: 0.1, tokens: 20), now: now, calendar: utc)
        XCTAssertEqual(l.costUSD, 2.1, accuracy: 1e-9)
        XCTAssertEqual(l.tokens, 520)
    }

    func testMidnightRollsOverButKeepsSessionBaselines() {
        var l = UsageLedger()
        l.record(StatusSnapshot(sessionId: "a", costUSD: 3.0, tokens: 300), now: at("2026-12-15T23:59:00Z"), calendar: utc)
        l.record(StatusSnapshot(sessionId: "a", costUSD: 3.5, tokens: 350), now: at("2026-12-16T00:01:00Z"), calendar: utc)
        XCTAssertEqual(l.day, "2026-12-16")
        XCTAssertEqual(l.costUSD, 0.5, accuracy: 1e-9) // only the spend after midnight
        XCTAssertEqual(l.tokens, 50)
    }

    func testSummaryAndExpiredWindows() {
        var l = UsageLedger()
        let now = at("2026-12-15T10:00:00Z")
        let t = now.timeIntervalSince1970
        l.record(StatusSnapshot(sessionId: "a", costUSD: 4.123, tokens: 1_234_567,
                                rateLimits: .init(fiveHour: .init(usedPercentage: 54.4, resetsAt: t + 3600),
                                                  sevenDay: .init(usedPercentage: 28, resetsAt: t + 86_400))),
                 now: now, calendar: utc)
        XCTAssertEqual(l.summary(now: now, calendar: utc), "5h 54% · 7d 28% · today $4.12 · 1.2M tok")
        // After the 5-hour window resets it's no longer shown.
        XCTAssertEqual(l.limitsText(now: now.addingTimeInterval(7200)), "7d 28%")
        // On a later day with no new data, today's totals read zero.
        XCTAssertEqual(l.summary(now: at("2026-12-17T10:00:00Z"), calendar: utc), "today $0.00 · 0 tok")
    }

    func testLimitsKeepLatestPerWindow() {
        var l = UsageLedger()
        let now = at("2026-12-15T10:00:00Z"), t = now.timeIntervalSince1970
        l.record(StatusSnapshot(sessionId: "a", costUSD: 0, tokens: 0,
                                rateLimits: .init(fiveHour: .init(usedPercentage: 10, resetsAt: t + 100), sevenDay: nil)),
                 now: now, calendar: utc)
        l.record(StatusSnapshot(sessionId: "b", costUSD: 0, tokens: 0,
                                rateLimits: .init(fiveHour: nil, sevenDay: .init(usedPercentage: 30, resetsAt: t + 200))),
                 now: now, calendar: utc)
        XCTAssertEqual(l.limitsText(now: now), "5h 10% · 7d 30%")
    }

    func testOldSessionsAreForgotten() {
        var l = UsageLedger()
        l.record(StatusSnapshot(sessionId: "old", costUSD: 1, tokens: 1), now: at("2026-12-10T10:00:00Z"), calendar: utc)
        l.record(StatusSnapshot(sessionId: "new", costUSD: 1, tokens: 1), now: at("2026-12-15T10:00:00Z"), calendar: utc)
        XCTAssertNil(l.sessions["old"])
    }

    func testCodableRoundTrip() throws {
        var l = UsageLedger()
        l.record(StatusSnapshot(sessionId: "a", costUSD: 1, tokens: 2), now: at("2026-12-15T10:00:00Z"), calendar: utc)
        XCTAssertEqual(try JSONDecoder().decode(UsageLedger.self, from: JSONEncoder().encode(l)), l)
    }

    func testFormatting() {
        XCTAssertEqual(UsageLedger.formatTokens(999), "999")
        XCTAssertEqual(UsageLedger.formatTokens(12_345), "12.3K")
        XCTAssertEqual(UsageLedger.formatCost(0.005), "$0.01")
    }
}

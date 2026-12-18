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
        XCTAssertEqual(s.contextTokens, 44096)
        XCTAssertEqual(s.rateLimits?.fiveHour?.usedPercentage, 54)
        XCTAssertEqual(s.rateLimits?.sevenDay?.resetsAt, 1797919200)
    }

    func testMissingOptionalPartsAreTolerated() throws {
        let s = try XCTUnwrap(StatusSnapshot.parse(Data(#"{"session_id":"x"}"#.utf8)))
        XCTAssertEqual(s.costUSD, 0)
        XCTAssertEqual(s.contextTokens, 0)
        XCTAssertNil(s.currentUsage); XCTAssertNil(s.promptCache); XCTAssertNil(s.lastCall); XCTAssertNil(s.paneText)
        XCTAssertNil(s.rateLimits)
        let partial = try XCTUnwrap(StatusSnapshot.parse(Data(#"{"session_id":"x","rate_limits":{"seven_day":{"used_percentage":3,"resets_at":5}}}"#.utf8)))
        XCTAssertNil(partial.rateLimits?.fiveHour)
        XCTAssertEqual(partial.rateLimits?.sevenDay?.usedPercentage, 3)
    }

    func testParsesPerRequestUsageAndPromptCache() throws {
        let json = #"""
        {"session_id":"s","cost":{"total_cost_usd":1},
         "context_window":{"total_input_tokens":62000,"total_output_tokens":300,"context_window_size":200000,
           "used_percentage":31,"current_usage":{"input_tokens":20,"output_tokens":300,
             "cache_creation_input_tokens":5980,"cache_read_input_tokens":56000}},
         "prompt_cache":{"warm":true,"caching_observed":true,"ttl":"5m","expires_at":1797367800,
           "requests":7,"misses":1,"hit_ratio":0.91}}
        """#
        let s = try XCTUnwrap(StatusSnapshot.parse(Data(json.utf8)))
        XCTAssertEqual(s.currentUsage, .init(input: 20, output: 300, cacheCreation: 5980, cacheRead: 56000))
        XCTAssertEqual(s.currentUsage?.promptTokens, 62_000)
        XCTAssertEqual(s.contextWindowSize, 200_000)
        XCTAssertEqual(s.promptCache, .init(hitRatio: 0.91, requests: 7, warm: true, expiresAt: 1797367800, ttl: "5m"))
        XCTAssertEqual(try XCTUnwrap(s.contextFillPercent), 31, accuracy: 1e-9)
        XCTAssertEqual(s.paneText, "ctx 31% · cache 91%")
    }

    func testPaneTextFallsBackAndStaysEmptyWhenUnknown() throws {
        // No prompt_cache: cache share comes from the last request; no window size: Claude's percentage.
        let json = #"""
        {"session_id":"s","context_window":{"total_input_tokens":1000,"total_output_tokens":0,"used_percentage":62.4,
          "current_usage":{"input_tokens":0,"output_tokens":0,"cache_creation_input_tokens":100,"cache_read_input_tokens":900}}}
        """#
        XCTAssertEqual(StatusSnapshot.parse(Data(json.utf8))?.paneText, "ctx 62% · cache 90%")
        // After /compact: null usage and percentage.
        let compact = #"{"session_id":"s","context_window":{"total_input_tokens":0,"total_output_tokens":0,"used_percentage":null,"current_usage":null}}"#
        let c = try XCTUnwrap(StatusSnapshot.parse(Data(compact.utf8)))
        XCTAssertNil(c.lastCall); XCTAssertNil(c.paneText)
        // Junk values are ignored rather than shown.
        let junk = #"{"session_id":"s","context_window":{"context_window_size":-5,"used_percentage":"lots","current_usage":"x"},"prompt_cache":{"hit_ratio":7,"requests":-1}}"#
        let j = try XCTUnwrap(StatusSnapshot.parse(Data(junk.utf8)))
        XCTAssertNil(j.contextWindowSize); XCTAssertNil(j.usedPercentage); XCTAssertNil(j.currentUsage); XCTAssertNil(j.promptCache?.requests)
        XCTAssertEqual(j.promptCache?.hitRatio, 1)
    }

    func testGarbageIsRejected() {
        XCTAssertNil(StatusSnapshot.parse(Data("not json".utf8)))
        XCTAssertNil(StatusSnapshot.parse(Data(#"{"cost":{}}"#.utf8))) // no session id
    }
}

final class UsageLedgerTests: XCTestCase {
    let utc: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }()
    func at(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    func snap(_ id: String = "a", cost: Double = 0, input: Int = 20, creation: Int = 0, read: Int = 0, output: Int = 0,
              requests: Int? = nil, hit: Double? = nil, window: Int? = 200_000) -> StatusSnapshot {
        let u = StatusSnapshot.Usage(input: input, output: output, cacheCreation: creation, cacheRead: read)
        return StatusSnapshot(sessionId: id, costUSD: cost, contextTokens: u.promptTokens + u.output, currentUsage: u,
                              contextWindowSize: window,
                              promptCache: requests == nil && hit == nil ? nil : .init(hitRatio: hit, requests: requests))
    }
    func compactSnap(_ id: String = "a", cost: Double = 0, requests: Int? = nil) -> StatusSnapshot {
        StatusSnapshot(sessionId: id, costUSD: cost, contextTokens: 0, contextWindowSize: 200_000,
                       promptCache: requests.map { .init(requests: $0) })
    }
    let now0 = ISO8601DateFormatter().date(from: "2026-12-15T10:00:00Z")!

    func testRequestCounterCountsEachRequestOnceAndSkipsRepeats() {
        var l = UsageLedger()
        l.record(snap(cost: 1.0, creation: 900, output: 80, requests: 1), now: now0, calendar: utc)
        l.record(snap(cost: 1.0, creation: 900, output: 80, requests: 1), now: now0, calendar: utc) // repeat
        l.record(snap(cost: 1.5, creation: 100, read: 900, output: 50, requests: 2), now: now0, calendar: utc)
        l.record(snap("b", cost: 0.25, creation: 480, output: 10, requests: 1), now: now0, calendar: utc)
        XCTAssertEqual(l.costUSD, 1.75, accuracy: 1e-9)
        XCTAssertEqual(l.tokens, (20 + 900 + 80) + (20 + 100 + 900 + 50) + (20 + 480 + 10))
        XCTAssertEqual(l.estimatedTokens, 0)
        XCTAssertEqual(l.promptTokens, 920 + 1020 + 500)
        XCTAssertEqual(l.cacheReadTokens, 900)
        XCTAssertEqual(try XCTUnwrap(l.cacheHitRatio), 900.0 / 2440, accuracy: 1e-9)
    }

    func testShrinkingContextIsNotACounterRestart() {
        // The bug this replaces: total_input is the CURRENT context, so a drop is not a restart.
        var l = UsageLedger()
        l.record(snap(read: 50_000, output: 100, requests: 1), now: now0, calendar: utc)
        l.record(snap(read: 8_000, output: 100, requests: 2), now: now0, calendar: utc)
        XCTAssertEqual(l.tokens, 50_120 + 8_120)
    }

    func testSkippedRequestsAreInterpolatedAndMarkedEstimated() {
        var l = UsageLedger()
        l.record(snap(read: 1_000, output: 100, requests: 1), now: now0, calendar: utc)
        let before = l.tokens
        // Requests 2, 3, 4 happened; only 4 was seen. Components go 1020 -> 1000/read,100 ... interpolate linearly.
        l.record(snap(input: 20, read: 4_000, output: 400, requests: 4), now: now0, calendar: utc)
        // input flat 20*3; read: 3*1000 + 3000*4/2 = 9000; output: 3*100 + 300*4/2 = 900
        XCTAssertEqual(l.tokens - before, 60 + 9_000 + 900)
        XCTAssertEqual(l.estimatedTokens, (60 + 9_000 + 900) - (20 + 4_000 + 400))
    }

    func testFirstSightOfLongRunningSessionCountsOneRequest() {
        var l = UsageLedger()
        l.record(snap(creation: 1_000, output: 100, requests: 500), now: now0, calendar: utc)
        XCTAssertEqual(l.tokens, 1_120)
        XCTAssertEqual(l.estimatedTokens, 0)
    }

    func testCounterRestartScalesNewRequestsWithoutHistory() {
        var l = UsageLedger()
        l.record(snap(read: 500, output: 100, requests: 9), now: now0, calendar: utc)
        let t = l.tokens
        l.record(snap(creation: 1_000, output: 100, requests: 3), now: now0, calendar: utc)
        XCTAssertEqual(l.tokens - t, 3 * 1_120)
        XCTAssertEqual(l.estimatedTokens, 2 * 1_120)
    }

    func testGarbageCountersAndTokensCannotOverflowOrFlood() {
        var l = UsageLedger()
        l.record(snap(read: 100, output: 10, requests: 1), now: now0, calendar: utc)
        let t = l.tokens
        l.record(snap(input: 100_000, requests: 1_000_000_000_000), now: now0, calendar: utc)
        XCTAssertLessThanOrEqual(l.tokens - t, UsageLedger.maxRequestsPerSnapshot * 100_000)
        let huge = StatusSnapshot.Usage(input: Int.max / 2, output: Int.max / 2, cacheCreation: Int.max / 2, cacheRead: Int.max / 2)
        XCTAssertGreaterThan(huge.processed, 0)
        l.record(StatusSnapshot(sessionId: "z", costUSD: 0, contextTokens: Int.max, currentUsage: huge,
                                promptCache: .init(requests: Int.max)), now: now0, calendar: utc)
        l.record(StatusSnapshot(sessionId: "z", costUSD: 0, contextTokens: Int.max, currentUsage: huge,
                                promptCache: .init(requests: Int.max - 1)), now: now0, calendar: utc)
        XCTAssertGreaterThan(l.tokens, 0)
    }

    func testExplicitNullCurrentUsageAddsNothingEvenWithStaleTotals() throws {
        let a = #"{"session_id":"s","context_window":{"total_input_tokens":100000,"total_output_tokens":10,"current_usage":null},"prompt_cache":{"requests":4}}"#
        let sn = try XCTUnwrap(StatusSnapshot.parse(Data(a.utf8)))
        XCTAssertNil(sn.lastCall)
        let absent = #"{"session_id":"s","context_window":{"total_input_tokens":100000,"total_output_tokens":10}}"#
        XCTAssertNotNil(try XCTUnwrap(StatusSnapshot.parse(Data(absent.utf8))).lastCall)
    }

    func testCompactAddsNothingAndNextRequestCountsOnce() {
        var l = UsageLedger()
        l.record(snap(read: 90_000, output: 100, requests: 1), now: now0, calendar: utc)
        let t = l.tokens
        l.record(compactSnap(requests: 2), now: now0, calendar: utc)
        XCTAssertEqual(l.tokens, t)
        l.record(compactSnap(requests: 2), now: now0, calendar: utc)
        l.record(snap(creation: 12_000, output: 80, requests: 3), now: now0, calendar: utc)
        XCTAssertEqual(l.tokens, t + 12_100)
        XCTAssertEqual(l.estimatedTokens, 0)
    }

    func testNewSessionAfterClearCountsFresh() {
        var l = UsageLedger()
        l.record(snap("old", read: 40_000, output: 90, requests: 1), now: now0, calendar: utc)
        l.record(snap("new", creation: 5_000, output: 60, requests: 1), now: now0, calendar: utc)
        XCTAssertEqual(l.tokens, 40_110 + 5_080)
    }

    func testCounterRestartInSameSessionCountsInFull() {
        var l = UsageLedger()
        l.record(snap(read: 1_000, requests: 1), now: now0, calendar: utc)
        l.record(snap(read: 1_000, requests: 8), now: now0, calendar: utc)
        let before = l.tokens
        l.record(snap(creation: 2_000, requests: 1), now: now0, calendar: utc)
        XCTAssertEqual(l.tokens - before, 2_020)
    }

    func testWithoutPromptCacheAChangedUsageCountsOnce() {
        var l = UsageLedger()
        l.record(snap(creation: 900, output: 50), now: now0, calendar: utc)
        l.record(snap(creation: 900, output: 50), now: now0, calendar: utc) // identical: a repeat
        l.record(snap(creation: 100, read: 900, output: 70), now: now0, calendar: utc)
        XCTAssertEqual(l.tokens, 970 + 1_090)
    }

    func testPayloadWithOnlyContextTotalsStillCountsTheLastResponse() throws {
        let json = #"{"session_id":"x","context_window":{"total_input_tokens":44092,"total_output_tokens":4}}"#
        let s = try XCTUnwrap(StatusSnapshot.parse(Data(json.utf8)))
        var l = UsageLedger()
        l.record(s, now: now0, calendar: utc); l.record(s, now: now0, calendar: utc)
        XCTAssertEqual(l.tokens, 44_096)
    }

    func testCostRestartCountsInFull() {
        var l = UsageLedger()
        l.record(snap(cost: 2.0, output: 5), now: now0, calendar: utc)
        l.record(snap(cost: 0.1, output: 6), now: now0, calendar: utc)
        XCTAssertEqual(l.costUSD, 2.1, accuracy: 1e-9)
    }

    func testMidnightRollsOverButKeepsSessionBaselines() {
        var l = UsageLedger()
        l.record(snap(cost: 3.0, creation: 300, requests: 1), now: at("2026-12-15T23:59:00Z"), calendar: utc)
        l.record(snap(cost: 3.5, creation: 50, read: 300, requests: 2), now: at("2026-12-16T00:01:00Z"), calendar: utc)
        XCTAssertEqual(l.day, "2026-12-16")
        XCTAssertEqual(l.costUSD, 0.5, accuracy: 1e-9) // only the spend after midnight
        XCTAssertEqual(l.tokens, 370)
        XCTAssertEqual(l.promptTokens, 370)
        XCTAssertEqual(l.cacheReadTokens, 300)
    }

    func testOldSavedLedgerStillDecodes() throws {
        let old = #"""
        {"day":"2026-12-15","costUSD":1.5,"tokens":900,
         "sessions":{"a":{"cost":1.5,"tokens":900,"at":1797327900}},
         "fiveHour":{"usedPercentage":10,"resetsAt":1797999999}}
        """#
        var l = try JSONDecoder().decode(UsageLedger.self, from: Data(old.utf8))
        XCTAssertEqual(l.tokens, 900); XCTAssertEqual(l.estimatedTokens, 0); XCTAssertNil(l.cacheHitRatio)
        XCTAssertEqual(l.fiveHour?.usedPercentage, 10)
        // The old baseline has no usage or counter, so the next snapshot counts as one request.
        l.record(snap(cost: 2.0, creation: 200, requests: 40), now: now0, calendar: utc)
        XCTAssertEqual(l.tokens, 900 + 220)
        XCTAssertEqual(l.costUSD, 1.5 + 0.5, accuracy: 1e-9)
    }

    func testSummaryAndExpiredWindows() {
        var l = UsageLedger()
        let now = at("2026-12-15T10:00:00Z")
        let t = now.timeIntervalSince1970
        l.record(StatusSnapshot(sessionId: "a", costUSD: 4.123, contextTokens: 1_234_567,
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
        l.record(StatusSnapshot(sessionId: "a", costUSD: 0, contextTokens: 0,
                                rateLimits: .init(fiveHour: .init(usedPercentage: 10, resetsAt: t + 100), sevenDay: nil)),
                 now: now, calendar: utc)
        l.record(StatusSnapshot(sessionId: "b", costUSD: 0, contextTokens: 0,
                                rateLimits: .init(fiveHour: nil, sevenDay: .init(usedPercentage: 30, resetsAt: t + 200))),
                 now: now, calendar: utc)
        XCTAssertEqual(l.limitsText(now: now), "5h 10% · 7d 30%")
    }

    func testOldSessionsAreForgotten() {
        var l = UsageLedger()
        l.record(StatusSnapshot(sessionId: "old", costUSD: 1, contextTokens: 1), now: at("2026-12-10T10:00:00Z"), calendar: utc)
        l.record(StatusSnapshot(sessionId: "new", costUSD: 1, contextTokens: 1), now: at("2026-12-15T10:00:00Z"), calendar: utc)
        XCTAssertNil(l.sessions["old"])
    }

    func testCodableRoundTrip() throws {
        var l = UsageLedger()
        l.record(StatusSnapshot(sessionId: "a", costUSD: 1, contextTokens: 2), now: at("2026-12-15T10:00:00Z"), calendar: utc)
        XCTAssertEqual(try JSONDecoder().decode(UsageLedger.self, from: JSONEncoder().encode(l)), l)
    }

    func testFormatting() {
        XCTAssertEqual(UsageLedger.formatTokens(999), "999")
        XCTAssertEqual(UsageLedger.formatTokens(12_345), "12.3K")
        XCTAssertEqual(UsageLedger.formatCost(0.005), "$0.01")
    }
}

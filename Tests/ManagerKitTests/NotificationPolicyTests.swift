import XCTest
@testable import ManagerKit

final class NotificationPolicyTests: XCTestCase {
    let running = TermStatus(state: .running, headline: "npm test · running")
    let idle = TermStatus(state: .idle, headline: "npm test finished in 42s")

    func n(_ old: TermStatus, _ new: TermStatus, _ d: TimeInterval? = nil, looking: Bool = false) -> Notice? {
        NotificationPolicy.notice(from: old, to: new, finishedDuration: d, userIsLooking: looking)
    }

    func testWaitingNotifies() {
        let w = TermStatus(state: .waiting, headline: "npx x · needs input", detail: "Ok to proceed? (y/n)")
        XCTAssertEqual(n(running, w)?.kind, .waiting)
        XCTAssertEqual(n(running, w)?.body, "npx x · needs input\nOk to proceed? (y/n)")
        XCTAssertNil(n(w, w)) // no repeat while still waiting
    }

    func testFailureNotifiesOnceOnTransition() {
        let f = TermStatus(state: .failed, headline: "tsc · error", detail: "a.ts:1:1: error TS2304")
        XCTAssertEqual(n(running, f)?.kind, .failed)
        XCTAssertNil(n(f, TermStatus(state: .failed, headline: "tsc · error", detail: "another"))) // still failed
    }

    func testLongCommandFinishing() {
        XCTAssertEqual(n(running, idle, 42)?.kind, .finished)
        XCTAssertNil(n(running, idle, 3)) // short: no noise
        XCTAssertNil(n(running, idle, nil))
    }

    func testNothingWhileUserIsLooking() {
        XCTAssertNil(n(running, TermStatus(state: .failed, headline: "x"), looking: true))
        XCTAssertNil(n(running, idle, 42, looking: true))
    }

    func testRunningToServingIsQuiet() {
        XCTAssertNil(n(running, TermStatus(state: .serving, headline: "vite · serving :5173", port: 5173)))
    }

    func testThrottle() {
        var t = NoticeThrottle()
        let t0 = Date()
        XCTAssertTrue(t.allow(.failed, for: "p1", at: t0))
        XCTAssertFalse(t.allow(.failed, for: "p1", at: t0.addingTimeInterval(5)))
        XCTAssertTrue(t.allow(.waiting, for: "p1", at: t0.addingTimeInterval(5)))   // other kind
        XCTAssertTrue(t.allow(.failed, for: "p2", at: t0.addingTimeInterval(5)))    // other terminal
        XCTAssertTrue(t.allow(.failed, for: "p1", at: t0.addingTimeInterval(31)))
        t.forget("p1")
        XCTAssertTrue(t.allow(.waiting, for: "p1", at: t0.addingTimeInterval(32)))
    }
}

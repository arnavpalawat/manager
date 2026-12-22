import XCTest
@testable import ManagerKit

final class RouterTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let a = Account(vendor: .claude, kind: .subscription, label: "A")
    private let b = Account(vendor: .openai, kind: .apiKey, label: "B")
    private let c = Account(vendor: .gemini, kind: .apiKey, label: "C")

    private var accounts: AccountList { AccountList(accounts: [a, b, c]) }

    private func route(_ ids: UUID...) -> Route {
        Route(name: "Main", chain: ids.map { RouteTarget(accountID: $0) })
    }

    // MARK: Candidates

    func testCandidatesKeepChainOrderWhenEveryAccountIsHealthy() {
        let r = route(c.id, a.id, b.id)
        XCTAssertEqual(Router.candidates(route: r, accounts: accounts, state: RouterState(), now: now).map(\.accountID),
                       [c.id, a.id, b.id])
    }

    func testCandidatesDropMissingAndDisabledAccounts() {
        var list = accounts
        var disabled = b
        disabled.enabled = false
        list.upsert(disabled)
        let r = route(UUID(), a.id, b.id, c.id)
        XCTAssertEqual(Router.candidates(route: r, accounts: list, state: RouterState(), now: now).map(\.accountID),
                       [a.id, c.id])
        XCTAssertEqual(Router.usableTargets(route: r, accounts: list).map(\.accountID), [a.id, c.id])
    }

    func testCandidatesSkipAccountsStillRestingButKeepThoseWhoseRestIsOver() {
        let state = RouterState(health: [
            a.id: AccountHealth(reason: .limited, until: now.addingTimeInterval(1)),
            b.id: AccountHealth(reason: .skipped, until: now),
            c.id: AccountHealth(reason: .limited, until: now.addingTimeInterval(-10)),
        ])
        XCTAssertEqual(Router.candidates(route: route(a.id, b.id, c.id), accounts: accounts, state: state, now: now)
            .map(\.accountID), [b.id, c.id])
    }

    func testAnEntryWithoutDeadlineBlocksUntilCleared() {
        let state = RouterState(health: [a.id: AccountHealth(reason: .unauthorized, until: nil)])
        let far = now.addingTimeInterval(365 * 86400)
        XCTAssertEqual(Router.candidates(route: route(a.id, b.id), accounts: accounts, state: state, now: far)
            .map(\.accountID), [b.id])
    }

    func testLaterDuplicatesOfTheSameAccountAndModelAreDropped() {
        let r = Route(name: "Dup", chain: [
            RouteTarget(accountID: a.id, model: .named("m1")),
            RouteTarget(accountID: b.id),
            RouteTarget(accountID: a.id, model: .named("m1"), smallModel: "small"),
            RouteTarget(accountID: a.id, model: .named("m2")),
        ])
        let got = Router.candidates(route: r, accounts: accounts, state: RouterState(), now: now)
        XCTAssertEqual(got.map(\.accountID), [a.id, b.id, a.id])
        XCTAssertEqual(got.map(\.model), [.named("m1"), .asRequested, .named("m2")])
        XCTAssertNil(got[0].smallModel)
    }

    func testEmptyRouteHasNoCandidates() {
        XCTAssertEqual(Router.candidates(route: route(), accounts: accounts, state: RouterState(), now: now), [])
    }

    // MARK: Reduce

    func testLimitedWithoutResetTimeRestsForTheDefaultCooldown() {
        var state = RouterState()
        Router.reduce(&state, account: a.id, outcome: .limited(until: nil), now: now)
        XCTAssertEqual(state.health[a.id], AccountHealth(reason: .limited, until: now.addingTimeInterval(300)))
    }

    func testLimitedKeepsTheVendorResetTimeWithinBounds() {
        var state = RouterState()
        let reset = now.addingTimeInterval(3600)
        Router.reduce(&state, account: a.id, outcome: .limited(until: reset), now: now)
        XCTAssertEqual(state.health[a.id]?.until, reset)
    }

    func testLimitedResetTimesInThePastOrTooFarAreClamped() {
        var state = RouterState()
        Router.reduce(&state, account: a.id, outcome: .limited(until: now.addingTimeInterval(-500)), now: now)
        XCTAssertEqual(state.health[a.id]?.until, now.addingTimeInterval(30))
        Router.reduce(&state, account: b.id, outcome: .limited(until: .distantFuture), now: now)
        XCTAssertEqual(state.health[b.id]?.until, now.addingTimeInterval(8 * 86400))
    }

    func testUnauthorizedBlocksWithoutDeadline() {
        var state = RouterState(health: [a.id: AccountHealth(reason: .limited, until: now.addingTimeInterval(60))])
        Router.reduce(&state, account: a.id, outcome: .unauthorized, now: now)
        XCTAssertEqual(state.health[a.id], AccountHealth(reason: .unauthorized, until: nil))
    }

    func testSuccessClearsOnlyThatAccount() {
        let other = AccountHealth(reason: .skipped, until: now.addingTimeInterval(60))
        var state = RouterState(health: [a.id: AccountHealth(reason: .unauthorized, until: nil), b.id: other])
        Router.reduce(&state, account: a.id, outcome: .success, now: now)
        XCTAssertEqual(state, RouterState(health: [b.id: other]))
    }

    func testTransientAndOtherChangeNothing() {
        let start = RouterState(health: [a.id: AccountHealth(reason: .limited, until: now.addingTimeInterval(60))])
        var state = start
        Router.reduce(&state, account: a.id, outcome: .transient, now: now)
        Router.reduce(&state, account: b.id, outcome: .other, now: now)
        XCTAssertEqual(state, start)
    }

    // MARK: Expire and next available

    func testExpireRemovesOnlyPassedDeadlines() {
        var state = RouterState(health: [
            a.id: AccountHealth(reason: .limited, until: now),
            b.id: AccountHealth(reason: .limited, until: now.addingTimeInterval(1)),
            c.id: AccountHealth(reason: .unauthorized, until: nil),
        ])
        Router.expire(&state, now: now)
        XCTAssertEqual(Set(state.health.keys), [b.id, c.id])
    }

    func testNextAvailableIsTheEarliestFutureDeadlineInTheRoute() {
        let outside = Account(vendor: .claude, kind: .apiKey, label: "Outside")
        var list = accounts
        list.upsert(outside)
        let state = RouterState(health: [
            a.id: AccountHealth(reason: .limited, until: now.addingTimeInterval(600)),
            b.id: AccountHealth(reason: .skipped, until: now.addingTimeInterval(120)),
            c.id: AccountHealth(reason: .unauthorized, until: nil),
            outside.id: AccountHealth(reason: .limited, until: now.addingTimeInterval(5)),
        ])
        XCTAssertEqual(Router.nextAvailable(route: route(a.id, b.id, c.id), accounts: list, state: state, now: now),
                       now.addingTimeInterval(120))
    }

    func testNextAvailableIsNilWhenNothingHasADeadline() {
        let state = RouterState(health: [a.id: AccountHealth(reason: .unauthorized, until: nil)])
        XCTAssertNil(Router.nextAvailable(route: route(a.id), accounts: accounts, state: state, now: now))
        XCTAssertNil(Router.nextAvailable(route: route(), accounts: accounts, state: state, now: now))
    }
}

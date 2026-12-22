import Foundation

/// The routing rules of the gateway as pure functions over `RouterState`, so every decision
/// about which account serves a request can be tested without a network or a clock.
public enum Router {
    /// How long an account rests after a limit reply that did not say when the quota resets.
    public static let defaultCooldown: TimeInterval = 5 * 60
    /// A vendor reset time in the past or a few seconds away would make the gateway hammer an
    /// exhausted account, so every rest lasts at least this long.
    public static let minCooldown: TimeInterval = 30
    /// The longest weekly quota window plus a day; a reset time further out is treated as bogus.
    public static let maxCooldown: TimeInterval = 8 * 24 * 60 * 60

    // MARK: Availability

    /// True when the account has no health entry, or its entry has a deadline that has passed.
    /// An entry without a deadline (a rejected login) blocks until the user clears it.
    public static func isAvailable(_ account: UUID, state: RouterState, now: Date) -> Bool {
        guard let health = state.health[account] else { return true }
        guard let until = health.until else { return false }
        return until <= now
    }

    /// The route's targets whose account exists and is enabled, in chain order, regardless of
    /// health. Empty means the route can never serve anything as configured.
    public static func usableTargets(route: Route, accounts: AccountList) -> [RouteTarget] {
        route.chain.filter { accounts.account($0.accountID)?.enabled == true }
    }

    /// The targets to try for one request, in chain order: usable, currently available, and
    /// without later repeats of the same account and model (a repeat could only fail the same
    /// way twice).
    public static func candidates(route: Route, accounts: AccountList, state: RouterState,
                                  now: Date) -> [RouteTarget] {
        var seen = Set<TargetKey>()
        return usableTargets(route: route, accounts: accounts).filter {
            isAvailable($0.accountID, state: state, now: now)
                && seen.insert(TargetKey(accountID: $0.accountID, model: $0.model)).inserted
        }
    }

    /// When the first blocked target of the route becomes available again, or nil when none of
    /// them has a deadline. Used for the `retry-after` of an exhausted chain.
    public static func nextAvailable(route: Route, accounts: AccountList, state: RouterState,
                                     now: Date) -> Date? {
        usableTargets(route: route, accounts: accounts)
            .compactMap { state.health[$0.accountID]?.until }
            .filter { $0 > now }
            .min()
    }

    // MARK: Transitions

    /// Applies what one upstream attempt said about its account.
    public static func reduce(_ state: inout RouterState, account: UUID, outcome: UpstreamOutcome, now: Date) {
        switch outcome {
        case .limited(let until):
            let wanted = until ?? now.addingTimeInterval(defaultCooldown)
            let earliest = now.addingTimeInterval(minCooldown)
            let latest = now.addingTimeInterval(maxCooldown)
            state.health[account] = AccountHealth(reason: .limited, until: min(max(wanted, earliest), latest))
        case .unauthorized:
            state.health[account] = AccountHealth(reason: .unauthorized, until: nil)
        case .success:
            state.health[account] = nil
        case .transient, .other:
            break
        }
    }

    /// Forgets rests that are over, so the health shown in the UI does not keep stale entries.
    public static func expire(_ state: inout RouterState, now: Date) {
        state.health = state.health.filter { _, health in
            guard let until = health.until else { return true }
            return until > now
        }
    }

    private struct TargetKey: Hashable {
        var accountID: UUID
        var model: TargetModel
    }
}

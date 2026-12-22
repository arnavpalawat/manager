import Foundation

/// `accounts.json` and `routing.json`, next to `config.json`. Neither file holds a secret:
/// keys and tokens live in a `SecretStore`.
///
/// Loading is tolerant the same way `loadConfig()` is: a missing file is simply empty, and a
/// file that exists but cannot be read or parsed loads as empty together with an error message
/// for the UI. Loading never writes, so a hand edit with a typo stays on disk until the user
/// fixes it; the caller decides whether to save over it.
extension JSONStore {
    public static let accountsFileName = "accounts.json"
    public static let routingFileName = "routing.json"

    // MARK: Accounts

    public func loadAccounts() -> (accounts: AccountList, error: String?) {
        let (value, error) = loadTolerant(AccountList.self, from: Self.accountsFileName, empty: AccountList())
        return (value, error)
    }

    public func saveAccounts(_ accounts: AccountList) throws {
        try save(accounts, to: Self.accountsFileName)
    }

    // MARK: Routing

    public func loadRouting() -> (routing: RoutingConfig, error: String?) {
        let (value, error) = loadTolerant(RoutingConfig.self, from: Self.routingFileName, empty: RoutingConfig())
        return (value, error)
    }

    public func saveRouting(_ routing: RoutingConfig) throws {
        try save(routing, to: Self.routingFileName)
    }

    // MARK: Consistency

    /// Routes that mention a deleted account (removed in the app or by hand from
    /// `accounts.json`) drop those chain entries. Run after loading both files, and after
    /// removing an account, so the router never sees a target it cannot resolve.
    public static func reconcile(accounts: AccountList, routing: RoutingConfig) -> RoutingConfig {
        var r = routing
        r.prune(keeping: Set(accounts.accounts.map(\.id)))
        return r
    }

    // MARK: Helpers

    private func loadTolerant<T: Decodable>(_ type: T.Type, from name: String, empty: T) -> (T, String?) {
        guard FileManager.default.fileExists(atPath: url(name).path) else { return (empty, nil) }
        guard let data = try? Data(contentsOf: url(name)) else { return (empty, "\(name) is unreadable") }
        do {
            return (try JSONDecoder().decode(T.self, from: data), nil)
        } catch {
            return (empty, "\(name) is invalid JSON; ignoring it until it's fixed")
        }
    }
}

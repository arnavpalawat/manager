import AppKit
import ManagerKit

/// App-side owner of the account gateway: the accounts and routes the user configured, the
/// loopback server Claude Code panes are pointed at, and what the gateway last reported about
/// each account. Everything here runs on the main thread; the gateway itself runs off it and
/// reads a snapshot that is replaced whenever the user changes something, so a running session
/// follows a new route on its very next request.
@MainActor
final class GatewayController {
    static let shared = GatewayController()

    /// Posted (on main) after anything a view might show has changed: accounts, routes, a
    /// pane's route, which account is serving a pane, usage, or cooldowns.
    static let didChange = Notification.Name("ManagerGatewayDidChange")
    /// How long "Skip to Next Account" rests the account that is serving a pane.
    static let skipInterval: TimeInterval = 30 * 60

    private(set) var accounts = AccountList()
    private(set) var routing = RoutingConfig()
    /// Set when `accounts.json` or `routing.json` exists but can't be read. Nothing is saved
    /// while it is set, so the unreadable file is never overwritten.
    private(set) var loadError: String?
    private(set) var health = RouterState()
    private(set) var usage: [UUID: AccountUsageSample] = [:]
    /// The account and model that answered each pane's latest request.
    private(set) var serving: [PaneID: (account: UUID, model: String)] = [:]
    private(set) var paths = AccountPaths(root: FileManager.default.temporaryDirectory)
    private(set) var secrets: SecretStore = InMemorySecretStore()

    /// Opens the route editor and the Accounts window (set by the app delegate, which owns
    /// the windows); route menus call these.
    var onEditRoutes: (() -> Void)?
    var onShowAccounts: (() -> Void)?

    private var overrides: [PaneID: RouteSelection] = [:]
    private var store: JSONStore?
    private var server: GatewayServer?
    private var core: GatewayCore?
    private var transport: URLSessionTransport?
    private let box = SnapshotBox()

    private init() {}

    /// True once the loopback server is listening. When it could not start, every pane behaves
    /// as Direct.
    var isRunning: Bool { server?.port != nil }

    // MARK: Lifecycle

    /// Call once at launch, before any terminal starts: a pane's launch file needs the
    /// gateway's address.
    func prepare(store: JSONStore) {
        self.store = store
        paths = AccountPaths(root: store.directory.appendingPathComponent("accounts", isDirectory: true))
        secrets = FileSecretStore(paths: paths)
        let a = store.loadAccounts(), r = store.loadRouting()
        accounts = a.accounts
        routing = JSONStore.reconcile(accounts: a.accounts, routing: r.routing)
        loadError = a.error ?? r.error
        if let loadError { NSLog("Manager: accounts not loaded, changes will not be saved: \(loadError)") }
        publish()

        let transport = URLSessionTransport(allowedHosts: URLSessionTransport.productionAllowedHosts)
        let credentials = CredentialResolver(
            stored: StoredCredentialSource(secrets: secrets),
            codex: CodexCredentialSource(paths: paths, transport: transport),
            gemini: GeminiCredentialSource(paths: paths, transport: transport))
        let core = GatewayCore(
            config: box, credentials: credentials,
            adapters: [.claude: ClaudeAdapter(), .openai: OpenAIAdapter(), .gemini: GeminiAdapter()],
            transport: transport,
            events: { event in
                // The gateway reports from its own tasks; views are main-thread only.
                DispatchQueue.main.async { MainActor.assumeIsolated { GatewayController.shared.receive(event) } }
            })
        let server = GatewayServer(handler: core)
        do {
            _ = try server.start()
            self.server = server
        } catch {
            NSLog("Manager: account gateway disabled, listener failed: \(error)")
        }
        self.core = core
        self.transport = transport
    }

    /// Call on quit, after terminals have been shut down.
    func teardown() {
        server?.stop()
        server = nil
        transport?.invalidate()
        transport = nil
        core = nil
    }

    // MARK: Panes

    /// The route in force for a pane: its own choice, else the app default.
    func selection(for pane: PaneID) -> RouteSelection {
        routing.validated(overrides[pane] ?? routing.defaultSelection)
    }

    func override(for pane: PaneID) -> RouteSelection? { overrides[pane] }

    /// Set a pane's own route (nil = follow the default).
    func setOverride(_ s: RouteSelection?, for pane: PaneID) {
        overrides[pane] = s.map(routing.validated)
        publish()
        changed()
    }

    func removePane(_ pane: PaneID) {
        overrides[pane] = nil
        serving[pane] = nil
        publish()
    }

    /// The `ANTHROPIC_BASE_URL` a pane's next `claude` should start with; nil means Direct.
    func baseURL(for pane: PaneID) -> String? {
        guard case .route = selection(for: pane) else { return nil }
        return server?.baseURL(for: pane)
    }

    /// "<account> · <model>" for the pane's Claude status line, once the gateway has served it.
    func servingText(for pane: PaneID) -> String? {
        guard case .route = selection(for: pane), let s = serving[pane],
              let account = accounts.account(s.account) else { return nil }
        return account.label + " · " + s.model
    }

    /// Rest the account serving this pane so its next request moves down the chain.
    func skipServingAccount(for pane: PaneID) {
        guard let s = serving[pane] else { return }
        core?.skip(account: s.account, for: Self.skipInterval)
    }

    /// Make an account available again (nil = all), for example after logging in again.
    func clearHealth(_ account: UUID?) { core?.clearHealth(account: account) }

    // MARK: Editing

    func setDefault(_ s: RouteSelection) {
        guard routing.validated(s) != routing.defaultSelection else { return }
        routing.setDefault(s)
        saveRouting()
    }

    /// Replace the routes (from the route editor), keeping the current default if it survives.
    func setRoutes(_ routes: [Route]) {
        var next = RoutingConfig(routes: routes, defaultSelection: routing.defaultSelection)
        next.prune(keeping: Set(accounts.accounts.map(\.id)))
        guard next != routing else { return }
        routing = next
        overrides = overrides.mapValues(next.validated)
        saveRouting()
    }

    /// Add or change an account. A non-nil `secret` (an API key or Claude token) is stored
    /// first, so an account never appears without the secret the user just entered.
    func upsert(_ account: Account, secret: String? = nil) throws {
        try paths.prepare(account.id)
        if let secret { try secrets.setSecret(secret, for: account.id) }
        accounts.upsert(account)
        clearHealth(account.id)
        saveAccounts()
    }

    /// Remove an account, everything stored for it (including vendor CLI logins), and its
    /// entries in every route.
    func remove(_ id: UUID) {
        accounts.remove(id)
        paths.remove(id)
        usage[id] = nil
        routing.prune(keeping: Set(accounts.accounts.map(\.id)))
        saveAccounts()
        saveRouting()
    }

    /// Whether the account has what it needs to serve a request.
    func isReady(_ account: Account) -> Bool {
        switch (account.vendor, account.kind) {
        case (.openai, .subscription): return CodexCredentialSource.isLoggedIn(paths: paths, account: account)
        case (.gemini, .subscription): return GeminiCredentialSource.isLoggedIn(paths: paths, account: account)
        default: return ((try? secrets.secret(for: account.id)) ?? nil) != nil
        }
    }

    /// One line for menus and tables: readiness, cooldown, then usage windows.
    func statusText(for account: Account, now: Date = Date()) -> String {
        guard account.enabled else { return "Off" }
        guard isReady(account) else { return account.kind == .apiKey ? "No key" : "Not signed in" }
        if let h = health.health[account.id], h.until.map({ $0 > now }) ?? true {
            switch h.reason {
            case .unauthorized: return "Sign-in rejected"
            case .limited: return "At limit" + (h.until.map { " until " + Self.clock.string(from: $0) } ?? "")
            case .skipped: return "Skipped" + (h.until.map { " until " + Self.clock.string(from: $0) } ?? "")
            }
        }
        guard let sample = usage[account.id], !sample.windows.isEmpty else { return "Ready" }
        return sample.windows.map { "\($0.label) \(Int(($0.utilization * 100).rounded()))%" }.joined(separator: " · ")
    }

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true
        return f
    }()

    // MARK: Private

    private func receive(_ event: GatewayEvent) {
        switch event {
        case .served(let pane, let account, let model):
            if let old = serving[pane], old.account == account, old.model == model { return }
            serving[pane] = (account, model)
        case .failedOver:
            break // the following .served and .health carry everything a view shows
        case .usage(let account, let sample):
            // Every reply carries a sample with a new timestamp; only new numbers are news.
            if usage[account]?.windows == sample.windows { return }
            usage[account] = sample
        case .health(let state):
            health = state
        }
        changed()
    }

    private func saveAccounts() {
        publish()
        changed()
        guard loadError == nil, let store else { return }
        do { try store.saveAccounts(accounts) } catch { NSLog("Manager: could not save accounts: \(error)") }
    }

    private func saveRouting() {
        publish()
        changed()
        guard loadError == nil, let store else { return }
        do { try store.saveRouting(routing) } catch { NSLog("Manager: could not save routes: \(error)") }
    }

    private func publish() {
        box.set(GatewaySnapshot(accounts: accounts, routing: routing, paneOverrides: overrides))
    }

    private func changed() {
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}

/// The gateway reads its configuration from its own tasks while the app writes it from main.
private final class SnapshotBox: GatewayConfigSource, @unchecked Sendable {
    private let lock = NSLock()
    private var value = GatewaySnapshot()

    func snapshot() -> GatewaySnapshot {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ v: GatewaySnapshot) {
        lock.lock()
        value = v
        lock.unlock()
    }
}

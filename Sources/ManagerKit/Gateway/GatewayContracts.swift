import Foundation

// The shared vocabulary of the account gateway. Everything here is a value type or a protocol;
// the pieces that implement them live in their own files and only meet through these.

// MARK: Secrets and credentials

/// One opaque secret per account: an API key or a Claude subscription token. Production stores
/// each as an owner-only file (`AccountPaths.secretFile`); tests use an in-memory fake.
public protocol SecretStore: Sendable {
    func secret(for account: UUID) throws -> String?
    func setSecret(_ secret: String, for account: UUID) throws
    func removeSecret(for account: UUID) throws
}

/// What the gateway needs to authenticate one upstream request. Never logged, never persisted
/// by the gateway, and never sent anywhere but the vendor host it belongs to.
public enum Credential: Equatable, Sendable {
    /// Claude subscription token: `Authorization: Bearer`.
    case claudeOAuth(token: String)
    /// Anthropic API key: `x-api-key`.
    case claudeKey(String)
    /// OpenAI API key against api.openai.com.
    case openAIKey(String)
    /// ChatGPT login made by the Codex CLI, against the ChatGPT Codex backend.
    case chatGPT(accessToken: String, accountID: String)
    /// Gemini API key against generativelanguage.googleapis.com.
    case geminiKey(String)
    /// Google login made by the Gemini CLI, against the Code Assist backend.
    case geminiOAuth(accessToken: String, projectID: String)
    /// Leave the credential Claude Code sent untouched. Used when a running session's pane is
    /// switched to Direct: its requests still arrive here and are relayed as the machine's
    /// own login.
    case clientOwn
}

public enum CredentialError: Error, Equatable, Sendable {
    /// Nothing stored for the account; the user has to log in or paste a key.
    case missing
    /// The stored login was rejected for good (expired or revoked refresh token).
    case loginRequired(String)
    /// A refresh or setup call failed in a way that may work later.
    case transient(String)
}

/// Produces a usable credential for an account, refreshing subscription logins when needed.
/// `forceRefresh` is set after the vendor answered 401 with the previous credential.
public protocol CredentialSource: Sendable {
    func credential(for account: Account, forceRefresh: Bool) async throws -> Credential
}

// MARK: Routing state

/// How one upstream attempt ended, as far as routing is concerned.
public enum UpstreamOutcome: Equatable, Sendable {
    case success
    /// The account's plan or quota is exhausted. `until` is the vendor's reset time when it
    /// gave one. The gateway moves to the next target and rests this account.
    case limited(until: Date?)
    /// The credential was rejected.
    case unauthorized
    /// Throttling, overload or a server error that says nothing about the account's quota.
    /// Relayed to Claude Code, which retries on its own.
    case transient
    /// Any other response (including client errors such as 400): relayed as-is.
    case other
}

/// Why and until when an account is being skipped.
public struct AccountHealth: Equatable, Sendable {
    public enum Reason: String, Equatable, Sendable {
        case limited, unauthorized, skipped
    }

    public var reason: Reason
    /// Nil means "until the user clears it" (a rejected login).
    public var until: Date?

    public init(reason: Reason, until: Date?) {
        self.reason = reason
        self.until = until
    }
}

/// Per-account cooldowns. In memory only: a relaunch starts with every account available and
/// re-learns limits from the first reply.
public struct RouterState: Equatable, Sendable {
    public var health: [UUID: AccountHealth]

    public init(health: [UUID: AccountHealth] = [:]) { self.health = health }
}

/// A route target with everything resolved for one attempt.
public struct ResolvedTarget: Sendable {
    public var account: Account
    public var credential: Credential
    public var model: TargetModel
    public var smallModel: String?

    public init(account: Account, credential: Credential, model: TargetModel, smallModel: String? = nil) {
        self.account = account
        self.credential = credential
        self.model = model
        self.smallModel = smallModel
    }
}

// MARK: Usage

/// One quota window as a vendor reports it.
public struct UsageWindow: Equatable, Sendable {
    /// Short label for menus and the status line: "5h", "7d", "day".
    public var label: String
    /// Fraction used, 0...1.
    public var utilization: Double
    public var resetsAt: Date?

    public init(label: String, utilization: Double, resetsAt: Date? = nil) {
        self.label = label
        self.utilization = min(max(utilization, 0), 1)
        self.resetsAt = resetsAt
    }
}

/// What one reply said about its account's quota.
public struct AccountUsageSample: Equatable, Sendable {
    public var windows: [UsageWindow]
    public var at: Date

    public init(windows: [UsageWindow], at: Date) {
        self.windows = windows
        self.at = at
    }
}

// MARK: Vendor adapters

/// Turns upstream bytes into Anthropic Messages bytes for Claude Code. One instance serves one
/// reply. Streaming replies are fed chunk by chunk; whatever `feed` returns is written to
/// Claude Code immediately.
public protocol StreamTranscoder {
    /// Headers for the reply to Claude Code (normally `content-type: text/event-stream`).
    var responseHeaders: HTTPHeaders { get }
    mutating func feed(_ chunk: Data) -> Data
    /// Called once when the upstream body ends cleanly.
    mutating func finish() -> Data
    /// Called instead of `finish` when the upstream body fails midway. Returns an Anthropic
    /// `error` event so Claude Code sees a clean failure, not a truncated stream.
    mutating func fail(_ message: String) -> Data
}

/// A complete, non-streamed reply to Claude Code.
public struct GatewayReply: Equatable, Sendable {
    public var status: Int
    public var headers: HTTPHeaders
    public var body: Data

    public init(status: Int, headers: HTTPHeaders = HTTPHeaders(), body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    /// An error in Anthropic's JSON shape, which Claude Code parses to decide whether to retry.
    public static func error(status: Int, type: String, message: String,
                             headers: HTTPHeaders = HTTPHeaders()) -> GatewayReply {
        var h = headers
        h.set("content-type", "application/json")
        let payload: [String: Any] = ["type": "error", "error": ["type": type, "message": message]]
        let body = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
        return GatewayReply(status: status, headers: h, body: body)
    }
}

public enum AdapterError: Error, Equatable, Sendable {
    /// The request cannot be served by this vendor (unsupported endpoint or content).
    case unsupported(String)
    /// Claude Code's request body could not be read as an Anthropic Messages request.
    case malformedRequest(String)
}

/// Everything vendor-specific about serving one Anthropic Messages request. Adapters do no
/// I/O: they build the request, read the reply head, and convert bytes.
public protocol VendorAdapter: Sendable {
    /// Builds the upstream request for Claude Code's `POST /v1/messages` call. The Claude
    /// adapter also accepts every other Anthropic API path and relays it; the others throw
    /// `AdapterError.unsupported` for anything but messages.
    func upstreamRequest(_ inbound: GatewayRequest, target: ResolvedTarget) throws -> OutboundRequest

    /// Classifies a reply head. `errorBody` is the collected body for non-2xx replies and empty
    /// otherwise.
    func outcome(status: Int, headers: HTTPHeaders, errorBody: Data, now: Date) -> UpstreamOutcome

    /// Quota information carried by a reply's headers, if any.
    func usage(headers: HTTPHeaders, now: Date) -> AccountUsageSample?

    /// The converter for a successful reply's body; nil relays the bytes unchanged (Claude).
    func transcoder(for inbound: GatewayRequest, target: ResolvedTarget) -> StreamTranscoder?

    /// Converts a non-2xx upstream reply into what Claude Code should see; nil relays it
    /// unchanged (Claude).
    func errorReply(status: Int, headers: HTTPHeaders, body: Data) -> GatewayReply?
}

// MARK: Server seam

/// Where a handler writes its reply. The server implements it over a socket; tests collect.
/// Calls arrive in order: `head` once, `write` any number of times, `end` once.
public protocol ResponseSink: Sendable {
    func head(status: Int, headers: HTTPHeaders) async throws
    func write(_ data: Data) async throws
    func end() async throws
}

extension ResponseSink {
    public func send(_ reply: GatewayReply) async throws {
        try await head(status: reply.status, headers: reply.headers)
        if !reply.body.isEmpty { try await write(reply.body) }
        try await end()
    }
}

/// The server hands every authenticated request to one of these. Implementations must always
/// finish the reply, including on failure.
public protocol GatewayHandling: Sendable {
    func handle(_ request: GatewayRequest, sink: ResponseSink) async
}

// MARK: Configuration and events

/// Everything the gateway reads per request. The app replaces the whole value when the user
/// changes something, so a running session picks the change up on its next request.
public struct GatewaySnapshot: Equatable, Sendable {
    public var accounts: AccountList
    public var routing: RoutingConfig
    /// Per-pane route overrides; a pane without one follows `routing.defaultSelection`.
    public var paneOverrides: [UUID: RouteSelection]

    public init(accounts: AccountList = AccountList(), routing: RoutingConfig = RoutingConfig(),
                paneOverrides: [UUID: RouteSelection] = [:]) {
        self.accounts = accounts
        self.routing = routing
        self.paneOverrides = paneOverrides
    }

    public func selection(for pane: UUID) -> RouteSelection {
        routing.validated(paneOverrides[pane] ?? routing.defaultSelection)
    }
}

public protocol GatewayConfigSource: Sendable {
    func snapshot() -> GatewaySnapshot
}

/// What the gateway tells the app. Delivered on an arbitrary queue; the app hops to main.
public enum GatewayEvent: Equatable, Sendable {
    /// A request from `pane` is being served by `account` with `model`.
    case served(pane: UUID, account: UUID, model: String)
    /// `from` was skipped for this request and `to` is being tried (nil: the chain is exhausted).
    case failedOver(pane: UUID, from: UUID, to: UUID?, reason: AccountHealth.Reason)
    case usage(account: UUID, sample: AccountUsageSample)
    case health(RouterState)
}

public typealias GatewayEventSink = @Sendable (GatewayEvent) -> Void

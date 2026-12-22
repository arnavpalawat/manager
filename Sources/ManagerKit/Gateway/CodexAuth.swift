import Foundation

/// Serves ChatGPT subscription accounts from the login the open-source Codex CLI wrote when
/// Manager ran `codex login` with `CODEX_HOME = AccountPaths.codexHome(for:)`.
///
/// The Codex CLI (or the Codex app) may be using the same folder at the same time, and ChatGPT
/// refresh tokens are single-use: whoever refreshes second with the old token is logged out.
/// So every refresh follows the CLI's own storage protocol (codex-rs `login/src/auth/storage.rs`
/// and `storage_commit.rs`): the writer lock `auth.lock`, then the commit lock `auth.json.lock`,
/// both `flock`s; a re-read under the lock; and an atomic, owner-only rewrite that keeps every
/// key this code does not understand.
public final class CodexCredentialSource: CredentialSource, @unchecked Sendable {
    private let paths: AccountPaths
    private let transport: HTTPTransport
    private let now: @Sendable () -> Date
    private let refreshTimeout: TimeInterval
    private let writerLockTimeout: TimeInterval
    private let commitLockTimeout: TimeInterval

    private let lock = NSLock()
    /// The access token most recently returned per account, so a 401 can tell whether the
    /// token it was rejected with is still the one on disk.
    private var handedOut: [UUID: String] = [:]
    private var gates: [UUID: CodexAsyncGate] = [:]

    public convenience init(paths: AccountPaths, transport: HTTPTransport,
                            now: @escaping @Sendable () -> Date = { Date() }) {
        self.init(paths: paths, transport: transport, now: now, refreshTimeout: 45,
                  writerLockTimeout: 30, commitLockTimeout: 5)
    }

    /// Timeouts are injectable so tests can exercise the lock-contention path quickly. The
    /// commit lock's 5 seconds matches the Codex CLI's own `try_lock` deadline.
    init(paths: AccountPaths, transport: HTTPTransport, now: @escaping @Sendable () -> Date,
         refreshTimeout: TimeInterval, writerLockTimeout: TimeInterval, commitLockTimeout: TimeInterval) {
        self.paths = paths
        self.transport = transport
        self.now = now
        self.refreshTimeout = refreshTimeout
        self.writerLockTimeout = writerLockTimeout
        self.commitLockTimeout = commitLockTimeout
    }

    // MARK: CredentialSource

    public func credential(for account: Account, forceRefresh: Bool) async throws -> Credential {
        guard account.vendor == .openai, account.kind == .subscription else { throw CredentialError.missing }
        let home = paths.codexHome(for: account.id)
        let file = CodexAuthFile(home: home)

        let first = try file.read().login
        let rejected = remembered(account.id) ?? first.accessToken
        if !forceRefresh && !needsRefresh(first) { return handOut(first, for: account.id) }

        // One refresh per account at a time in this process: callers that queued behind a
        // refresh find the rotated tokens on disk and use them.
        let gate = self.gate(for: account.id)
        await gate.acquire()
        defer { gate.release() }

        let current = try file.read().login
        if forceRefresh {
            if current.accessToken != rejected { return handOut(current, for: account.id) }
        } else if !needsRefresh(current) {
            return handOut(current, for: account.id)
        }

        let writer = try await CodexFileLock.acquire(file.writerLockURL, timeout: writerLockTimeout)
        defer { writer.release() }
        let underLock = try file.read().login
        if !underLock.sameTokens(as: current) { return handOut(underLock, for: account.id) }

        let reply = try await refresh(current)

        let commit = try await CodexFileLock.acquire(file.commitLockURL, timeout: commitLockTimeout)
        defer { commit.release() }
        var (root, onDisk) = try file.read()
        // Only a writer that skipped `auth.lock` can get here; its login wins and the tokens
        // just issued are dropped rather than overwrite it.
        guard onDisk.sameTokens(as: current) else { return handOut(onDisk, for: account.id) }
        reply.apply(to: &root, at: now())
        do {
            try file.write(root)
        } catch {
            throw CredentialError.transient("Could not save the refreshed ChatGPT login.")
        }
        onDisk = try CodexLogin(root: root)
        return handOut(onDisk, for: account.id)
    }

    // MARK: Account helpers

    /// True when the account's Codex folder holds a usable ChatGPT login.
    public static func isLoggedIn(paths: AccountPaths, account: Account) -> Bool {
        guard account.vendor == .openai, account.kind == .subscription else { return false }
        return (try? CodexAuthFile(home: paths.codexHome(for: account.id)).read()) != nil
    }

    /// The plan ("plus", "pro", …) and email from the login's id_token, cleaned for display.
    public static func planAndEmail(paths: AccountPaths, account: Account) -> (plan: String?, email: String?) {
        guard account.vendor == .openai, account.kind == .subscription,
              let login = try? CodexAuthFile(home: paths.codexHome(for: account.id)).read().login,
              let claims = CodexJWT.payload(login.idToken) else { return (nil, nil) }
        let auth = claims[CodexJWT.authClaim] as? [String: Any]
        let profile = claims["https://api.openai.com/profile"] as? [String: Any]
        let email = (claims["email"] as? String) ?? (profile?["email"] as? String)
        return (displayText(auth?["chatgpt_plan_type"] as? String), displayText(email))
    }

    /// Creates the account's `CODEX_HOME` (0700) and, unless one exists, a `config.toml` that
    /// makes `codex login` store the login in `auth.json`. Without it the CLI may choose the
    /// system keyring, where the gateway cannot read or refresh it. Idempotent; never rewrites
    /// a config the user or the CLI already has.
    public static func prepareHome(paths: AccountPaths, account: Account) throws {
        try paths.prepare(account.id)
        let home = paths.codexHome(for: account.id)
        let fm = FileManager.default
        let attrs: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try fm.createDirectory(at: home, withIntermediateDirectories: true, attributes: attrs)
        try fm.setAttributes(attrs, ofItemAtPath: home.path)
        let config = home.appendingPathComponent("config.toml")
        let fd = open(config.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if fd < 0 {
            if errno == EEXIST { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        try writeAll(fd, Data(configToml.utf8))
    }

    /// The whole `config.toml` written by `prepareHome`.
    public static let configToml = "cli_auth_credentials_store = \"file\"\n"

    // MARK: Refresh

    /// The Codex CLI refreshes when the access token expires within 5 minutes, or, when its
    /// expiry cannot be read, once the last refresh is more than 8 days old.
    private func needsRefresh(_ login: CodexLogin) -> Bool {
        let at = now()
        if let exp = CodexJWT.expiry(login.accessToken) {
            return exp <= at.addingTimeInterval(CodexRefresh.expiryWindow)
        }
        guard let last = login.lastRefresh else { return false }
        return last < at.addingTimeInterval(-CodexRefresh.staleInterval)
    }

    private func refresh(_ login: CodexLogin) async throws -> CodexRefresh.Reply {
        let request = CodexRefresh.request(for: login)
        let transport = self.transport
        let timeout = refreshTimeout
        let outcome: (status: Int, body: Data)
        do {
            outcome = try await withThrowingTaskGroup(of: (status: Int, body: Data)?.self) { group in
                group.addTask {
                    let response = try await transport.send(request)
                    return (response.status, try await response.collect(limit: CodexRefresh.maxReplyBytes))
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    return nil
                }
                defer { group.cancelAll() }
                guard let first = try await group.next(), let done = first else { throw CancellationError() }
                return done
            }
        } catch {
            throw CredentialError.transient("The ChatGPT token refresh request did not complete.")
        }
        return try CodexRefresh.interpret(status: outcome.status, body: outcome.body)
    }

    // MARK: State

    private func gate(for id: UUID) -> CodexAsyncGate {
        lock.lock()
        defer { lock.unlock() }
        if let g = gates[id] { return g }
        let g = CodexAsyncGate()
        gates[id] = g
        return g
    }

    private func remembered(_ id: UUID) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return handedOut[id]
    }

    private func handOut(_ login: CodexLogin, for id: UUID) -> Credential {
        lock.lock()
        handedOut[id] = login.accessToken
        lock.unlock()
        return .chatGPT(accessToken: login.accessToken, accountID: login.accountID)
    }

    /// Claims are shown in menus, so control and format characters are dropped and the length
    /// is capped.
    private static func displayText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let kept = raw.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
        }
        let text = String(String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces).prefix(100))
        return text.isEmpty ? nil : text
    }
}

// MARK: Login record

/// The fields of `auth.json` this code uses. Everything else stays in the raw dictionary and is
/// written back untouched.
struct CodexLogin: Equatable {
    var accessToken: String
    var refreshToken: String
    var idToken: String
    var accountID: String
    var issuer: String?
    var clientID: String?
    var lastRefresh: Date?

    /// Mirrors the CLI's `resolved_mode`: an explicit `auth_mode` must be "chatgpt"; an older
    /// file without one is a ChatGPT login unless it carries an API key or another method.
    init(root: [String: Any]) throws {
        if let mode = root["auth_mode"] {
            guard (mode as? String) == "chatgpt" else { throw CredentialError.missing }
        } else {
            let others = ["OPENAI_API_KEY", "personal_access_token", "bedrock_api_key", "bedrock_access_keys"]
            guard others.allSatisfy({ root[$0] == nil || root[$0] is NSNull }) else { throw CredentialError.missing }
        }
        guard let tokens = root["tokens"] as? [String: Any],
              let access = tokens["access_token"] as? String, CodexToken.isValidAccess(access),
              let refresh = tokens["refresh_token"] as? String, CodexToken.isValidOpaque(refresh),
              let id = tokens["id_token"] as? String, CodexToken.isValidOpaque(id) else {
            throw CredentialError.missing
        }
        let claimed = (CodexJWT.payload(id)?[CodexJWT.authClaim] as? [String: Any])?["chatgpt_account_id"] as? String
        guard let account = (tokens["account_id"] as? String).flatMap({ $0.isEmpty ? nil : $0 }) ?? claimed,
              CodexToken.isValidAccountID(account) else { throw CredentialError.missing }
        accessToken = access
        refreshToken = refresh
        idToken = id
        accountID = account
        let provenance = tokens["oauth_provenance"] as? [String: Any]
        issuer = provenance?["issuer"] as? String
        clientID = provenance?["client_id"] as? String
        lastRefresh = (root["last_refresh"] as? String).flatMap(CodexTime.parse)
    }

    /// Whether another writer rotated the login since this snapshot was taken.
    func sameTokens(as other: CodexLogin) -> Bool {
        accessToken == other.accessToken && refreshToken == other.refreshToken
    }
}

/// Character and size limits for values that end up in HTTP headers or request bodies.
enum CodexToken {
    static let maxLength = 16 << 10

    /// Access tokens are JWTs and go into an `Authorization` header.
    static func isValidAccess(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= maxLength && s.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0))
        }
    }

    /// Refresh and id tokens only travel inside JSON, so printable ASCII is enough.
    static func isValidOpaque(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= maxLength && s.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
    }

    /// The ChatGPT account id goes into the `chatgpt-account-id` header.
    static func isValidAccountID(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 128 && s.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_".unicodeScalars.contains($0))
        }
    }
}

// MARK: JWT

/// Reads claims from our own tokens. No signature check: the token came from our own file and
/// is only used to decide when to refresh and what to show.
enum CodexJWT {
    static let authClaim = "https://api.openai.com/auth"

    static func payload(_ jwt: String) -> [String: Any]? {
        guard jwt.utf8.count <= CodexToken.maxLength else { return nil }
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        guard let data = Data(base64Encoded: b64) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func expiry(_ jwt: String) -> Date? {
        guard let exp = payload(jwt)?["exp"] as? NSNumber, CFGetTypeID(exp) != CFBooleanGetTypeID() else { return nil }
        return Date(timeIntervalSince1970: exp.doubleValue)
    }
}

// MARK: Time

/// `last_refresh` is RFC 3339 as written by chrono, with up to nanosecond fractions that
/// `ISO8601DateFormatter` does not accept, so the fraction is dropped before parsing.
enum CodexTime {
    static func parse(_ s: String) -> Date? {
        let plain = s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: plain)
    }

    static func format(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: d)
    }
}

// MARK: Token endpoint

enum CodexRefresh {
    static let host = "auth.openai.com"
    static let defaultEndpoint = URL(string: "https://auth.openai.com/oauth/token")!
    /// The Codex CLI's public OAuth client id.
    static let defaultClientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    static let expiryWindow: TimeInterval = 5 * 60
    static let staleInterval: TimeInterval = 8 * 24 * 60 * 60
    static let maxReplyBytes = 64 << 10

    /// The error codes after which the refresh token can never work again.
    static let permanentCodes: Set<String> = ["refresh_token_expired", "refresh_token_reused", "refresh_token_invalidated"]

    /// The issuer recorded with the login is honoured only when it is auth.openai.com itself,
    /// so a tampered file can never send the refresh token to another host.
    static func endpoint(issuer: String?) -> URL {
        guard let issuer, let c = URLComponents(string: issuer), c.scheme?.lowercased() == "https",
              c.host?.lowercased() == host, c.user == nil, c.password == nil, c.port == nil || c.port == 443,
              c.query == nil, c.fragment == nil else { return defaultEndpoint }
        var path = c.path
        while path.hasSuffix("/") { path.removeLast() }
        guard path.unicodeScalars.allSatisfy({
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "/-_.".unicodeScalars.contains($0))
        }), !path.contains("..") else { return defaultEndpoint }
        return URL(string: "https://" + host + path + "/oauth/token") ?? defaultEndpoint
    }

    static func clientID(_ recorded: String?) -> String {
        guard let recorded, !recorded.isEmpty, recorded.count <= 100, recorded.unicodeScalars.allSatisfy({
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0))
        }) else { return defaultClientID }
        return recorded
    }

    static func request(for login: CodexLogin) -> OutboundRequest {
        let payload = ["grant_type": "refresh_token", "client_id": clientID(login.clientID),
                       "refresh_token": login.refreshToken]
        let body = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
        let headers = HTTPHeaders([("content-type", "application/json"), ("accept", "application/json")])
        return OutboundRequest(method: "POST", url: endpoint(issuer: login.issuer), headers: headers, body: body)
    }

    /// The fields a successful refresh returned; absent ones keep their stored value.
    struct Reply {
        var idToken: String?
        var accessToken: String?
        var refreshToken: String?

        func apply(to root: inout [String: Any], at time: Date) {
            var tokens = root["tokens"] as? [String: Any] ?? [:]
            if let idToken { tokens["id_token"] = idToken }
            if let accessToken { tokens["access_token"] = accessToken }
            if let refreshToken { tokens["refresh_token"] = refreshToken }
            root["tokens"] = tokens
            root["last_refresh"] = CodexTime.format(time)
        }
    }

    /// Classifies the token endpoint's answer the way the Codex CLI does. Messages are fixed
    /// strings: the endpoint's body may echo the refresh token, so none of it is ever quoted.
    static func interpret(status: Int, body: Data) throws -> Reply {
        guard (200..<300).contains(status) else {
            let code = errorCode(body)?.lowercased()
            if status == 401 || code.map(permanentCodes.contains) == true || (status == 400 && code == "invalid_grant") {
                throw CredentialError.loginRequired(loginMessage(code))
            }
            throw CredentialError.transient("ChatGPT token refresh failed with HTTP \(status).")
        }
        let invalid = CredentialError.transient("ChatGPT token refresh returned an unreadable reply.")
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { throw invalid }
        func field(_ key: String, _ valid: (String) -> Bool) throws -> String? {
            guard let value = json[key], !(value is NSNull) else { return nil }
            guard let s = value as? String, valid(s) else { throw invalid }
            return s
        }
        let reply = Reply(idToken: try field("id_token") { CodexToken.isValidOpaque($0) && CodexJWT.payload($0) != nil },
                          accessToken: try field("access_token", CodexToken.isValidAccess),
                          refreshToken: try field("refresh_token", CodexToken.isValidOpaque))
        return reply
    }

    /// Where the CLI looks for an OAuth error code: `error` as a string, `error.code`, or `code`.
    static func errorCode(_ body: Data) -> String? {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return nil }
        func text(_ v: Any?) -> String? {
            guard let s = v as? String, !s.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return s
        }
        return text(json["error"]) ?? text((json["error"] as? [String: Any])?["code"]) ?? text(json["code"])
    }

    private static func loginMessage(_ code: String?) -> String {
        switch code {
        case "refresh_token_expired": return "The ChatGPT login has expired. Sign in again."
        case "refresh_token_reused": return "The ChatGPT login was refreshed elsewhere and is no longer valid. Sign in again."
        case "refresh_token_invalidated": return "The ChatGPT login was revoked. Sign in again."
        default: return "The ChatGPT login was rejected. Sign in again."
        }
    }
}

// MARK: auth.json on disk

/// `$CODEX_HOME/auth.json` and its two lock files, read and written defensively.
struct CodexAuthFile {
    static let maxBytes = 256 << 10

    let home: URL
    var url: URL { home.appendingPathComponent("auth.json") }
    /// Taken by the CLI around every credential read-modify-write (`lock_for_write`).
    var writerLockURL: URL { home.appendingPathComponent("auth.lock") }
    /// Taken by the CLI around each commit (`CommittedStorage::lock`), 5 second deadline.
    var commitLockURL: URL { home.appendingPathComponent("auth.json.lock") }

    /// The raw document and the login in it. A missing, symlinked, oversized or unreadable file,
    /// or one without a ChatGPT login, is `CredentialError.missing`.
    func read() throws -> (root: [String: Any], login: CodexLogin) {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw CredentialError.missing }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= off_t(Self.maxBytes) else {
            throw CredentialError.missing
        }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 16 << 10)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 { throw CredentialError.missing }
            if n == 0 { break }
            data.append(contentsOf: buf[0..<n])
            if data.count > Self.maxBytes { throw CredentialError.missing }
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw CredentialError.missing
        }
        return (root, try CodexLogin(root: root))
    }

    /// Pretty JSON to a 0600 temp file in the same folder, fsync, then an atomic rename, so a
    /// concurrent reader sees either the old or the new document and never a torn one.
    func write(_ root: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: root,
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let temp = home.appendingPathComponent(".auth-" + UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var renamed = false
        defer { if !renamed { unlink(temp.path) } }
        do {
            defer { close(fd) }
            try writeAll(fd, data)
            guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        guard rename(temp.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        renamed = true
    }
}

private func writeAll(_ fd: Int32, _ data: Data) throws {
    try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        var offset = 0
        while offset < raw.count {
            let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            offset += n
        }
    }
}

// MARK: Locks

/// An exclusive `flock` on a lock file, the same lock type Rust's `File::lock`/`try_lock` take
/// in the Codex CLI. Polled rather than blocking so a waiting refresh never parks a thread.
private final class CodexFileLock: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32

    private init(fd: Int32) { self.fd = fd }

    static func acquire(_ url: URL, timeout: TimeInterval) async throws -> CodexFileLock {
        let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CredentialError.transient("Could not open the Codex login lock.") }
        let deadline = Date().addingTimeInterval(timeout)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, Date() < deadline, !Task.isCancelled else {
                close(fd)
                throw CredentialError.transient("The Codex login is locked by another process.")
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return CodexFileLock(fd: fd)
    }

    /// Unlocks by closing; safe to call more than once.
    func release() {
        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0 else { return }
        close(fd)
        fd = -1
    }

    deinit { release() }
}

/// A FIFO async mutex: waiters suspend instead of blocking a thread.
private final class CodexAsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if held {
                waiters.append(c)
                lock.unlock()
            } else {
                held = true
                lock.unlock()
                c.resume()
            }
        }
    }

    func release() {
        lock.lock()
        if waiters.isEmpty {
            held = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        }
    }
}

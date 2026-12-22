import Foundation

/// Serves Gemini subscription accounts from the login the open-source Gemini CLI made when Manager
/// ran it with `GEMINI_CLI_HOME = AccountPaths.geminiHome(for:)`. The CLI keeps a google-auth-library
/// credentials file there; this class refreshes it the same way the CLI would and looks up the
/// Code Assist project every generate call has to name.
///
/// Concurrency: every request for an account joins the one resolution already running for it, so a
/// burst of requests causes at most one token refresh and one project lookup. A forced call (after
/// a 401) never reuses a resolution that was not itself forced.
public final class GeminiCredentialSource: CredentialSource, @unchecked Sendable {
    private let paths: AccountPaths
    private let transport: HTTPTransport
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (UInt64) async throws -> Void

    private let lock = NSLock()
    private var inflight: [UUID: Inflight] = [:]
    /// Tokens this process refreshed, kept in case writing them back to the CLI's file failed.
    private var refreshed: [UUID: GeminiOAuthFile.Token] = [:]
    private var projects: [UUID: GeminiProjectCache] = [:]

    private struct Inflight {
        let id: UUID
        let forced: Bool
        let task: Task<Credential, Error>
    }

    public convenience init(paths: AccountPaths, transport: HTTPTransport,
                            now: @escaping @Sendable () -> Date = { Date() }) {
        self.init(paths: paths, transport: transport, now: now,
                  sleep: { try await Task.sleep(nanoseconds: $0) })
    }

    /// `sleep` waits between onboarding polls; tests pass one that returns at once.
    init(paths: AccountPaths, transport: HTTPTransport, now: @escaping @Sendable () -> Date,
         sleep: @escaping @Sendable (UInt64) async throws -> Void) {
        self.paths = paths
        self.transport = transport
        self.now = now
        self.sleep = sleep
    }

    public func credential(for account: Account, forceRefresh: Bool) async throws -> Credential {
        guard account.vendor == .gemini, account.kind == .subscription else { throw CredentialError.missing }
        while true {
            let (entry, joined) = lock.withLock { () -> (Inflight, Bool) in
                if let existing = inflight[account.id] { return (existing, true) }
                let id = UUID()
                let task = Task { () throws -> Credential in
                    defer { self.finish(account.id, id) }
                    return try await self.resolve(account, force: forceRefresh)
                }
                let entry = Inflight(id: id, forced: forceRefresh, task: task)
                inflight[account.id] = entry
                return (entry, false)
            }
            // A forced caller must not take a token that may be the one the vendor just rejected:
            // it waits for the unforced run to end and then starts (or joins) a forced one.
            if joined && forceRefresh && !entry.forced {
                _ = try? await entry.task.value
                continue
            }
            return try await entry.task.value
        }
    }

    private func finish(_ account: UUID, _ id: UUID) {
        lock.withLock {
            if inflight[account]?.id == id { inflight[account] = nil }
        }
    }

    private func resolve(_ account: Account, force: Bool) async throws -> Credential {
        if force { forgetProject(account) }
        var token = try await accessToken(account, force: force)
        do {
            let project = try await projectID(account, token: token.value)
            return .geminiOAuth(accessToken: token.value, projectID: project)
        } catch GeminiSetupFailure.unauthorized {
            // The access token looked fresh but Google rejected it (revoked early, clock skew).
            // One refresh is worth trying; a second rejection means the login itself is bad.
            guard !token.wasRefreshed else { throw CredentialError.loginRequired(Self.rejectedMessage) }
            token = try await accessToken(account, force: true)
            do {
                let project = try await projectID(account, token: token.value)
                return .geminiOAuth(accessToken: token.value, projectID: project)
            } catch GeminiSetupFailure.unauthorized {
                throw CredentialError.loginRequired(Self.rejectedMessage)
            }
        }
    }

    private static let rejectedMessage = "Google rejected this Gemini login. Log in again."

    // MARK: Access token

    /// Refresh this long before the stated expiry, as the CLI does, so a token never expires
    /// while a long request is still streaming.
    static let refreshMargin: TimeInterval = 5 * 60

    private func accessToken(_ account: Account, force: Bool) async throws -> (value: String, wasRefreshed: Bool) {
        let url = Self.credentialsFile(paths: paths, account: account.id)
        let file = try GeminiOAuthFile.load(url)
        let threshold = now().addingTimeInterval(Self.refreshMargin)
        if !force {
            if let current = file.token, current.expiry > threshold { return (current.value, false) }
            let kept = lock.withLock { refreshed[account.id] }
            if let kept, kept.expiry > threshold { return (kept.value, false) }
        }
        guard let refreshToken = file.refreshToken else {
            throw CredentialError.loginRequired("The Gemini login has no refresh token. Log in again.")
        }
        let reply = try await refresh(refreshToken: refreshToken)
        lock.withLock { refreshed[account.id] = reply.token }
        // A failed write only costs a refresh on the next launch; the token is kept in memory.
        try? GeminiOAuthFile.merge(reply, into: url)
        return (reply.token.value, true)
    }

    private func refresh(refreshToken: String) async throws -> GeminiOAuthFile.Refresh {
        guard let client = GeminiOAuthClient.load(paths: paths) else {
            throw CredentialError.loginRequired(
                "Gemini sign-ins need the Gemini CLI's OAuth client. Add it to "
                    + GeminiOAuthClient.fileName + " in Manager's accounts folder; the README says how.")
        }
        let request = GeminiOAuth.refreshRequest(refreshToken: refreshToken, client: client)
        let response: InboundResponse
        let body: Data
        do {
            response = try await transport.send(request)
            body = try await response.collect(limit: GeminiOAuthFile.maxBytes)
        } catch {
            throw CredentialError.transient("Could not reach Google to refresh the Gemini login.")
        }
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        if (200..<300).contains(response.status) {
            guard let json, let reply = GeminiOAuthFile.Refresh(json: json, now: now()) else {
                throw CredentialError.transient("Google sent an unreadable reply to the Gemini login refresh.")
            }
            return reply
        }
        if [400, 401].contains(response.status), (json?["error"] as? String) == "invalid_grant" {
            throw CredentialError.loginRequired("The Gemini login has expired or was revoked. Log in again.")
        }
        // Anything else (throttling, outages, an unexpected client error) says nothing certain
        // about the login, so the account is only skipped for this request.
        throw CredentialError.transient("Google refused to refresh the Gemini login (HTTP \(response.status)).")
    }

    // MARK: Code Assist project

    private func forgetProject(_ account: Account) {
        lock.withLock { projects[account.id] = nil }
        try? FileManager.default.removeItem(at: Self.projectCacheFile(paths: paths, account: account.id))
    }

    private func projectID(_ account: Account, token: String) async throws -> String {
        let configured = try GeminiProject.validatedConfigured(account.projectID)
        let cacheURL = Self.projectCacheFile(paths: paths, account: account.id)
        if let hit = lock.withLock({ projects[account.id] }), hit.configured == configured { return hit.project }
        if let stored = GeminiProjectCache.load(cacheURL), stored.configured == configured {
            lock.withLock { projects[account.id] = stored }
            return stored.project
        }
        let project = try await GeminiProject.setUp(configured: configured, token: token, transport: transport,
                                                     sleep: sleep)
        let entry = GeminiProjectCache(configured: configured, project: project)
        lock.withLock { projects[account.id] = entry }
        try? entry.save(cacheURL)
        return project
    }

    // MARK: Files

    static func credentialsFile(paths: AccountPaths, account: UUID) -> URL {
        paths.geminiHome(for: account).appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("oauth_creds.json")
    }

    static func accountsFile(paths: AccountPaths, account: UUID) -> URL {
        paths.geminiHome(for: account).appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("google_accounts.json")
    }

    static func projectCacheFile(paths: AccountPaths, account: UUID) -> URL {
        paths.geminiHome(for: account).appendingPathComponent("manager-project.json")
    }

    /// True when the CLI has left a login that can still be refreshed. For the accounts list.
    public static func isLoggedIn(paths: AccountPaths, account: Account) -> Bool {
        (try? GeminiOAuthFile.load(credentialsFile(paths: paths, account: account.id)))?.refreshToken != nil
    }

    /// The Google address the CLI recorded at login, for display only.
    public static func email(paths: AccountPaths, account: Account) -> String? {
        guard let data = try? GeminiPrivateFile.read(accountsFile(paths: paths, account: account.id), limit: 64 << 10),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let active = json["active"] as? String else { return nil }
        let clean = GeminiProject.displayText(active, limit: 254)
        return clean.contains("@") && !clean.contains(" ") ? clean : nil
    }
}

// MARK: OAuth client

/// The OAuth client the Gemini CLI signs in with. Google only refreshes a login for the client
/// that issued it, so the gateway has to present the CLI's own client id and secret. They are
/// published in the CLI's source (packages/core/src/code_assist/oauth2.ts, OAUTH_CLIENT_ID and
/// OAUTH_CLIENT_SECRET), but they are deliberately not part of this repository: the user copies
/// them once into a local file next to the account folders.
public struct GeminiOAuthClient: Equatable, Sendable {
    public static let fileName = "gemini-oauth-client.json"
    static let maxBytes = 4 << 10

    public var id: String
    public var secret: String

    public init?(id: String, secret: String) {
        guard Self.isPlausible(id), Self.isPlausible(secret) else { return nil }
        self.id = id
        self.secret = secret
    }

    public static func fileURL(paths: AccountPaths) -> URL {
        paths.root.appendingPathComponent(fileName)
    }

    /// Reads `{"client_id": "...", "client_secret": "..."}`. Nil when the file is missing, a
    /// symlink, too large, or holds anything but two plain values.
    public static func load(paths: AccountPaths) -> GeminiOAuthClient? {
        guard let data = try? GeminiPrivateFile.read(fileURL(paths: paths), limit: maxBytes),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = json["client_id"] as? String, let secret = json["client_secret"] as? String else {
            return nil
        }
        return GeminiOAuthClient(id: id, secret: secret)
    }

    /// Both values go into a form body sent to Google; anything outside this set is refused.
    static func isPlausible(_ s: String) -> Bool {
        (8...256).contains(s.utf8.count) && s.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0))
        }
    }
}

// MARK: OAuth constants

enum GeminiOAuth {
    static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!

    static func refreshRequest(refreshToken: String, client: GeminiOAuthClient) -> OutboundRequest {
        let fields = [
            ("refresh_token", refreshToken),
            ("client_id", client.id),
            ("client_secret", client.secret),
            ("grant_type", "refresh_token"),
        ]
        let body = fields.map { formEncode($0.0) + "=" + formEncode($0.1) }.joined(separator: "&")
        return OutboundRequest(method: "POST", url: tokenURL,
                               headers: HTTPHeaders([("Content-Type", "application/x-www-form-urlencoded")]),
                               body: Data(body.utf8))
    }

    /// Percent-encodes everything outside RFC 3986's unreserved set, so `+`, `/` and `=` in a
    /// token survive form decoding.
    static func formEncode(_ s: String) -> String {
        var out = ""
        for byte in s.utf8 {
            let c = Character(Unicode.Scalar(byte))
            if byte < 0x80 && (c.isLetter || c.isNumber || "-._~".contains(c)) {
                out.append(c)
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    /// Tokens go into an Authorization header and a form body, so only visible ASCII is accepted.
    static func isPlausibleToken(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 8192 && s.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7F }
    }
}

// MARK: Credentials file

/// The google-auth-library `Credentials` JSON the CLI writes. Only the fields the gateway needs
/// are read; every other key is preserved when a refreshed token is written back.
struct GeminiOAuthFile {
    static let maxBytes = 64 << 10

    struct Token: Equatable, Sendable {
        var value: String
        var expiry: Date
    }

    /// What a successful refresh returned, already checked.
    struct Refresh {
        var token: Token
        var fields: [String: Any]

        /// Google normally leaves out `expires_in` only on error replies; an hour is its usual
        /// lifetime, and a wrong guess is corrected by the forced refresh after a 401.
        init?(json: [String: Any], now: Date) {
            guard let access = json["access_token"] as? String, GeminiOAuth.isPlausibleToken(access) else {
                return nil
            }
            let seconds = (json["expires_in"] as? NSNumber)?.doubleValue ?? 3600
            let expiry = now.addingTimeInterval(max(0, seconds))
            token = Token(value: access, expiry: expiry)
            var fields: [String: Any] = [
                "access_token": access,
                "expiry_date": NSNumber(value: Int64((expiry.timeIntervalSince1970 * 1000).rounded())),
            ]
            for key in ["refresh_token", "scope", "token_type", "id_token"] {
                if let v = json[key] as? String, !v.isEmpty { fields[key] = v }
            }
            if let r = fields["refresh_token"] as? String, !GeminiOAuth.isPlausibleToken(r) {
                fields["refresh_token"] = nil
            }
            self.fields = fields
        }
    }

    var token: Token?
    var refreshToken: String?

    /// Missing file: `.missing`. A file that is present but unusable (a symlink, too large, not
    /// JSON) needs a fresh login, which rewrites it.
    static func load(_ url: URL) throws -> GeminiOAuthFile {
        let data: Data
        do {
            data = try GeminiPrivateFile.read(url, limit: maxBytes)
        } catch GeminiPrivateFile.Failure.absent {
            throw CredentialError.missing
        } catch {
            throw CredentialError.loginRequired("The Gemini login file could not be read safely. Log in again.")
        }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw CredentialError.loginRequired("The Gemini login file is damaged. Log in again.")
        }
        var file = GeminiOAuthFile()
        if let r = json["refresh_token"] as? String, GeminiOAuth.isPlausibleToken(r) { file.refreshToken = r }
        if let a = json["access_token"] as? String, GeminiOAuth.isPlausibleToken(a),
           let ms = (json["expiry_date"] as? NSNumber)?.doubleValue, ms.isFinite {
            file.token = Token(value: a, expiry: Date(timeIntervalSince1970: ms / 1000))
        }
        return file
    }

    /// Writes a refresh's fields over the file's current object, keeping the refresh token and
    /// every key this code does not know, the same merge the CLI itself does.
    static func merge(_ refresh: Refresh, into url: URL) throws {
        var object: [String: Any] = [:]
        if let data = try? GeminiPrivateFile.read(url, limit: maxBytes),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            object = json
        }
        object.merge(refresh.fields) { _, new in new }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try GeminiPrivateFile.writeAtomically(data, to: url)
    }
}

// MARK: Project setup

/// Why a Code Assist setup call failed, before it is turned into a `CredentialError`.
enum GeminiSetupFailure: Error {
    case unauthorized
}

/// The project id cached per account so onboarding is not repeated on every launch. `configured`
/// is the account's own project id when the lookup ran; a change to it invalidates the entry.
struct GeminiProjectCache: Codable, Equatable, Sendable {
    var configured: String?
    var project: String

    static func load(_ url: URL) -> GeminiProjectCache? {
        guard let data = try? GeminiPrivateFile.read(url, limit: 4096),
              let entry = try? JSONDecoder().decode(GeminiProjectCache.self, from: data),
              GeminiProject.isValidID(entry.project),
              entry.configured.map(GeminiProject.isValidID) ?? true else { return nil }
        return entry
    }

    func save(_ url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try GeminiPrivateFile.writeAtomically(try enc.encode(self), to: url)
    }
}

/// The Code Assist setup dance from packages/core/src/code_assist/setup.ts: `loadCodeAssist`, and
/// for an account that has never used Code Assist, `onboardUser` plus polling its operation.
enum GeminiProject {
    static let base = "https://cloudcode-pa.googleapis.com/v1internal"
    static let freeTier = "free-tier"
    static let legacyTier = "legacy-tier"
    static let pollInterval: UInt64 = 5_000_000_000
    /// Two minutes of polling at five-second intervals.
    static let maxPolls = 24

    static let needsProjectMessage = "This Google account needs a Google Cloud project id. "
        + "Set the project id on the account in Manager's account settings."

    /// Project ids go into JSON bodies the vendor adapter builds, so only the characters Google
    /// uses in project ids (including domain-scoped `example.com:project`) are accepted.
    static func isValidID(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 128 && s.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-._:".unicodeScalars.contains($0))
        }
    }

    static func validatedConfigured(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespaces)
        if s.isEmpty { return nil }
        guard isValidID(s) else {
            throw CredentialError.loginRequired("The Google Cloud project id set on this account is not valid.")
        }
        // The CLI refuses project numbers too: Code Assist only accepts the string id.
        if s.allSatisfy(\.isNumber) {
            throw CredentialError.loginRequired("The account's Google Cloud project is set to a project number. "
                                                + "Use the project id (for example my-project-123) instead.")
        }
        return s
    }

    static func setUp(configured: String?, token: String, transport: HTTPTransport,
                      sleep: @Sendable (UInt64) async throws -> Void) async throws -> String {
        var load: [String: Any] = ["metadata": metadata(duetProject: configured)]
        if let configured { load["cloudaicompanionProject"] = configured }
        let loaded = try await call("POST", ":loadCodeAssist", body: load, token: token, transport: transport)

        if loaded["currentTier"] is [String: Any] {
            if let project = projectField(loaded["cloudaicompanionProject"]) { return project }
            if let configured { return configured }
            throw ineligible(loaded)
        }
        try checkValidation(loaded)

        let tierID = defaultTier(loaded)
        var onboard: [String: Any] = ["tierId": tierID]
        if tierID == freeTier {
            // The free tier uses a Google-managed project; naming one makes onboarding fail.
            onboard["metadata"] = metadata(duetProject: nil)
        } else {
            if let configured { onboard["cloudaicompanionProject"] = configured }
            onboard["metadata"] = metadata(duetProject: configured)
        }
        var operation = try await call("POST", ":onboardUser", body: onboard, token: token, transport: transport)
        if (operation["done"] as? Bool) != true {
            guard let name = operation["name"] as? String, isValidOperationName(name) else {
                throw CredentialError.transient("Google did not finish setting up Gemini Code Assist.")
            }
            var polls = 0
            while (operation["done"] as? Bool) != true {
                guard polls < maxPolls else {
                    throw CredentialError.transient("Google is still setting up Gemini Code Assist. Try again shortly.")
                }
                polls += 1
                do {
                    try await sleep(pollInterval)
                } catch {
                    throw CredentialError.transient("Gemini Code Assist setup was interrupted.")
                }
                operation = try await call("GET", "/" + name, body: nil, token: token, transport: transport)
            }
        }
        let response = operation["response"] as? [String: Any]
        if let project = projectField(response?["cloudaicompanionProject"]) { return project }
        if let configured { return configured }
        throw ineligible(loaded)
    }

    static func metadata(duetProject: String?) -> [String: Any] {
        var m: [String: Any] = ["ideType": "IDE_UNSPECIFIED", "platform": "PLATFORM_UNSPECIFIED",
                                "pluginType": "GEMINI"]
        if let duetProject { m["duetProject"] = duetProject }
        return m
    }

    /// `loadCodeAssist` names the project as a string; onboarding replies use `{ id, name }`.
    static func projectField(_ value: Any?) -> String? {
        let raw: String?
        if let s = value as? String {
            raw = s
        } else if let o = value as? [String: Any] {
            raw = o["id"] as? String
        } else {
            raw = nil
        }
        guard let raw, isValidID(raw) else { return nil }
        return raw
    }

    static func defaultTier(_ loaded: [String: Any]) -> String {
        let tiers = loaded["allowedTiers"] as? [[String: Any]] ?? []
        if let tier = tiers.first(where: { ($0["isDefault"] as? Bool) == true }),
           let id = tier["id"] as? String, !id.isEmpty, id.count <= 64,
           id.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-") }) {
            return id
        }
        return legacyTier
    }

    /// Operation names go into the request path, so only `operations/...`-style names made of
    /// path-safe characters are followed; anything else could steer the request elsewhere.
    static func isValidOperationName(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 512, !s.hasPrefix("/"), !s.contains("//") else { return false }
        guard s.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." }) else { return false }
        return s.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-._/".unicodeScalars.contains($0))
        }
    }

    static func checkValidation(_ loaded: [String: Any]) throws {
        let tiers = loaded["ineligibleTiers"] as? [[String: Any]] ?? []
        guard let tier = tiers.first(where: {
            ($0["reasonCode"] as? String) == "VALIDATION_REQUIRED" && $0["validationUrl"] is String
        }) else { return }
        var message = "Google needs you to verify this account in a browser before Gemini can be used"
        if let raw = tier["validationUrl"] as? String, let url = safeHTTPSURL(raw) {
            message += ": " + url
        } else {
            message += "."
        }
        throw CredentialError.loginRequired(message)
    }

    static func ineligible(_ loaded: [String: Any]) -> CredentialError {
        let reasons = (loaded["ineligibleTiers"] as? [[String: Any]] ?? [])
            .compactMap { $0["reasonMessage"] as? String }
            .map { displayText($0, limit: 200) }
            .filter { !$0.isEmpty }
            .prefix(3)
        if reasons.isEmpty { return .loginRequired(needsProjectMessage) }
        return .loginRequired(reasons.joined(separator: ", ") + ". " + needsProjectMessage)
    }

    static func safeHTTPSURL(_ raw: String) -> String? {
        guard raw.count <= 2048, raw.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 0x20 && $0.value < 0x7F }),
              let url = URL(string: raw), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return raw
    }

    /// Text from Google that ends up in a message shown to the user: no control or format
    /// characters, one line, bounded length.
    static func displayText(_ raw: String, limit: Int) -> String {
        let kept = raw.unicodeScalars.map { scalar -> Unicode.Scalar in
            CharacterSet.controlCharacters.contains(scalar) || scalar.properties.generalCategory == .format
                ? " " : scalar
        }
        let text = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces)
        return String(text.prefix(limit))
    }

    /// One Code Assist call. Errors never carry the reply body: it is Google's text, not ours to
    /// relay, and the request carried a token.
    static func call(_ method: String, _ suffix: String, body: [String: Any]?, token: String,
                     transport: HTTPTransport) async throws -> [String: Any] {
        guard let url = URL(string: base + suffix) else {
            throw CredentialError.transient("Gemini Code Assist setup failed.")
        }
        var headers = HTTPHeaders()
        headers.add("Authorization", "Bearer " + token)
        headers.add("Content-Type", "application/json")
        let data = try body.map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) } ?? Data()
        let response: InboundResponse
        let reply: Data
        do {
            response = try await transport.send(OutboundRequest(method: method, url: url, headers: headers, body: data))
            reply = try await response.collect(limit: 1 << 20)
        } catch {
            throw CredentialError.transient("Could not reach Google's Gemini Code Assist service.")
        }
        switch response.status {
        case 200..<300:
            guard let json = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any] else {
                throw CredentialError.transient("Google's Gemini Code Assist service sent an unreadable reply.")
            }
            return json
        case 401:
            throw GeminiSetupFailure.unauthorized
        case 403:
            throw CredentialError.loginRequired("Google refused Gemini Code Assist access for this login. "
                                                + "A Workspace or paid account needs a Google Cloud project id "
                                                + "with the Gemini for Google Cloud API enabled.")
        default:
            throw CredentialError.transient("Gemini Code Assist setup failed (HTTP \(response.status)).")
        }
    }
}

// MARK: Owner-only files

/// Reads and writes the small private files of a vendor login without following symlinks, so a
/// planted link cannot make the gateway read or overwrite something else.
enum GeminiPrivateFile {
    enum Failure: Error, Equatable {
        case absent
        case refused
    }

    static func read(_ url: URL, limit: Int) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw errno == ENOENT || errno == ENOTDIR ? Failure.absent : Failure.refused }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= off_t(limit) else {
            throw Failure.refused
        }
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit else {
            if info.st_size == 0 { return Data() }
            throw Failure.refused
        }
        return data
    }

    /// Temp file in the same folder, created 0600 and exclusive, then renamed over the target.
    /// Renaming replaces a symlink at `url` rather than writing through it.
    static func writeAtomically(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        let temp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.refused }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            guard fchmod(fd, 0o600) == 0 else { throw Failure.refused }
            try handle.write(contentsOf: data)
            try handle.close()
            guard rename(temp.path, url.path) == 0 else { throw Failure.refused }
        } catch {
            unlink(temp.path)
            throw Failure.refused
        }
    }
}

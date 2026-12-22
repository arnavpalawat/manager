import XCTest
@testable import ManagerKit

/// Replays scripted token-endpoint replies and records every request; never touches a network.
private final class ScriptedTransport: HTTPTransport, @unchecked Sendable {
    enum Step {
        case reply(Int, String)
        case fail
    }

    private let lock = NSLock()
    private var steps: [Step]
    private var sent: [OutboundRequest] = []
    private let delay: UInt64

    init(_ steps: [Step] = [], delayMillis: UInt64 = 0) {
        self.steps = steps
        self.delay = delayMillis * 1_000_000
    }

    var requests: [OutboundRequest] {
        lock.lock()
        defer { lock.unlock() }
        return sent
    }

    private func record(_ request: OutboundRequest) -> Step {
        lock.lock()
        defer { lock.unlock() }
        sent.append(request)
        return steps.isEmpty ? .fail : steps.removeFirst()
    }

    func send(_ request: OutboundRequest) async throws -> InboundResponse {
        let step = record(request)
        if delay > 0 { try await Task.sleep(nanoseconds: delay) }
        guard case .reply(let status, let body) = step else { throw URLError(.notConnectedToInternet) }
        let stream = AsyncThrowingStream<Data, Error> { c in
            c.yield(Data(body.utf8))
            c.finish()
        }
        return InboundResponse(status: status, headers: HTTPHeaders([("content-type", "application/json")]),
                               body: stream)
    }
}

final class CodexAuthTests: XCTestCase {
    private var root: URL!
    private var paths: AccountPaths!
    private let account = Account(vendor: .openai, kind: .subscription, label: "ChatGPT")
    private let clock = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("codexauth-\(UUID().uuidString)")
        paths = AccountPaths(root: root)
        try CodexCredentialSource.prepareHome(paths: paths, account: account)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    // MARK: Helpers

    private var home: URL { paths.codexHome(for: account.id) }
    private var authURL: URL { home.appendingPathComponent("auth.json") }

    private func jwt(_ claims: [String: Any]) -> String {
        func b64(_ d: Data) -> String {
            d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let header = b64(Data(#"{"alg":"none","typ":"JWT"}"#.utf8))
        let body = b64(try! JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys]))
        return header + "." + body + ".c2ln"
    }

    /// An access token that expires `seconds` after the test clock.
    private func access(_ tag: String, expiresIn seconds: TimeInterval) -> String {
        jwt(["exp": clock.timeIntervalSince1970 + seconds, "tag": tag])
    }

    private func idToken(account: String = "acct-claim", plan: String = "plus",
                         email: String = "user@example.com") -> String {
        jwt(["email": email, CodexJWT.authClaim: ["chatgpt_account_id": account, "chatgpt_plan_type": plan]])
    }

    private func writeAuth(access: String, refresh: String = "rt-old", accountID: Any? = "acct-1",
                           extraTokens: [String: Any] = [:], extraRoot: [String: Any] = [:],
                           lastRefresh: String? = "2026-12-01T00:00:00.123456789Z", mode: Any? = "chatgpt") throws {
        var tokens: [String: Any] = ["id_token": idToken(), "access_token": access, "refresh_token": refresh]
        if let accountID { tokens["account_id"] = accountID }
        tokens.merge(extraTokens) { $1 }
        var doc: [String: Any] = ["OPENAI_API_KEY": NSNull(), "tokens": tokens]
        if let mode { doc["auth_mode"] = mode }
        if let lastRefresh { doc["last_refresh"] = lastRefresh }
        doc.merge(extraRoot) { $1 }
        try writeRaw(JSONSerialization.data(withJSONObject: doc))
    }

    private func writeRaw(_ data: Data) throws {
        try data.write(to: authURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authURL.path)
    }

    private func readAuth() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: authURL)) as? [String: Any])
    }

    private func source(_ transport: ScriptedTransport, lockTimeout: TimeInterval = 30) -> CodexCredentialSource {
        let now = clock
        return CodexCredentialSource(paths: paths, transport: transport, now: { now }, refreshTimeout: 5,
                                     writerLockTimeout: lockTimeout, commitLockTimeout: lockTimeout)
    }

    private func refreshReply(access: String? = nil, refresh: String? = nil, id: String? = nil) -> ScriptedTransport.Step {
        var body: [String: Any] = [:]
        if let access { body["access_token"] = access }
        if let refresh { body["refresh_token"] = refresh }
        if let id { body["id_token"] = id }
        return .reply(200, String(decoding: try! JSONSerialization.data(withJSONObject: body), as: UTF8.self))
    }

    private func holdLock(_ name: String) -> Int32 {
        let fd = open(home.appendingPathComponent(name).path, O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        return fd
    }

    private func assertLocksFree(file: StaticString = #filePath, line: UInt = #line) {
        for name in ["auth.lock", "auth.json.lock"] {
            let path = home.appendingPathComponent(name).path
            guard FileManager.default.fileExists(atPath: path) else { continue }
            let fd = open(path, O_RDWR)
            XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0, "\(name) still held", file: file, line: line)
            close(fd)
        }
    }

    private func credentialError(_ s: CodexCredentialSource, force: Bool = false,
                                 for acct: Account? = nil) async -> CredentialError? {
        do {
            _ = try await s.credential(for: acct ?? account, forceRefresh: force)
            return nil
        } catch {
            return error as? CredentialError
        }
    }

    // MARK: Reading

    func testValidTokenIsUsedWithoutNetwork() async throws {
        let token = access("a", expiresIn: 3600)
        try writeAuth(access: token)
        let transport = ScriptedTransport()
        let cred = try await source(transport).credential(for: account, forceRefresh: false)
        XCTAssertEqual(cred, .chatGPT(accessToken: token, accountID: "acct-1"))
        XCTAssertTrue(transport.requests.isEmpty)
        assertLocksFree()
    }

    func testAccountIDFallsBackToIDTokenClaim() async throws {
        let token = access("a", expiresIn: 3600)
        try writeAuth(access: token, accountID: NSNull())
        let cred = try await source(ScriptedTransport()).credential(for: account, forceRefresh: false)
        XCTAssertEqual(cred, .chatGPT(accessToken: token, accountID: "acct-claim"))
    }

    func testNonSubscriptionOrNonOpenAIAccountsAreMissing() async throws {
        try writeAuth(access: access("a", expiresIn: 3600))
        let s = source(ScriptedTransport())
        for other in [Account(id: account.id, vendor: .openai, kind: .apiKey, label: "k"),
                      Account(id: account.id, vendor: .claude, kind: .subscription, label: "c")] {
            let error = await credentialError(s, for: other)
            XCTAssertEqual(error, .missing)
            XCTAssertFalse(CodexCredentialSource.isLoggedIn(paths: paths, account: other))
        }
    }

    func testApiKeyAuthModeIsMissing() async throws {
        try writeAuth(access: access("a", expiresIn: 3600), extraRoot: ["OPENAI_API_KEY": "sk-test"], mode: "apikey")
        let error = await credentialError(source(ScriptedTransport()))
        XCTAssertEqual(error, .missing)
        XCTAssertFalse(CodexCredentialSource.isLoggedIn(paths: paths, account: account))
    }

    func testLegacyFileWithoutAuthModeIsChatGPTUnlessItHoldsAnAPIKey() async throws {
        let token = access("a", expiresIn: 3600)
        try writeAuth(access: token, mode: nil)
        let cred = try await source(ScriptedTransport()).credential(for: account, forceRefresh: false)
        XCTAssertEqual(cred, .chatGPT(accessToken: token, accountID: "acct-1"))
        try writeAuth(access: token, extraRoot: ["OPENAI_API_KEY": "sk-test"], mode: nil)
        let error = await credentialError(source(ScriptedTransport()))
        XCTAssertEqual(error, .missing)
    }

    func testMissingMalformedSymlinkedAndOversizedFilesAreMissing() async throws {
        let s = source(ScriptedTransport())
        var error = await credentialError(s)
        XCTAssertEqual(error, .missing, "no file")

        try writeRaw(Data("{not json".utf8))
        error = await credentialError(s)
        XCTAssertEqual(error, .missing, "malformed")

        try writeRaw(Data(#"{"auth_mode":"chatgpt","tokens":{"access_token":"a b","refresh_token":"r","id_token":"x"}}"#.utf8))
        error = await credentialError(s)
        XCTAssertEqual(error, .missing, "header-unsafe token")

        try writeRaw(Data(#"{"auth_mode":"chatgpt"}"#.utf8))
        error = await credentialError(s)
        XCTAssertEqual(error, .missing, "no tokens")

        try writeRaw(Data(repeating: 0x20, count: 300 << 10))
        error = await credentialError(s)
        XCTAssertEqual(error, .missing, "oversized")

        try FileManager.default.removeItem(at: authURL)
        let elsewhere = root.appendingPathComponent("elsewhere.json")
        try writeAuth(access: access("a", expiresIn: 3600))
        try FileManager.default.moveItem(at: authURL, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: authURL, withDestinationURL: elsewhere)
        error = await credentialError(s)
        XCTAssertEqual(error, .missing, "symlink")
        XCTAssertFalse(CodexCredentialSource.isLoggedIn(paths: paths, account: account))
    }

    // MARK: Refresh

    func testNearExpiryTriggersOneRefreshWithExactBody() async throws {
        try writeAuth(access: access("old", expiresIn: 120))
        let fresh = access("new", expiresIn: 3600)
        let transport = ScriptedTransport([refreshReply(access: fresh, refresh: "rt-new")])
        let cred = try await source(transport).credential(for: account, forceRefresh: false)
        XCTAssertEqual(cred, .chatGPT(accessToken: fresh, accountID: "acct-1"))
        XCTAssertEqual(transport.requests.count, 1)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.url.absoluteString, "https://auth.openai.com/oauth/token")
        XCTAssertEqual(request.headers["content-type"], "application/json")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: String])
        XCTAssertEqual(body, ["grant_type": "refresh_token", "client_id": "app_EMoamEEZ73f0CkXaXp7hrann",
                              "refresh_token": "rt-old"])
        assertLocksFree()
    }

    func testStaleLastRefreshTriggersRefreshWhenExpiryIsUnreadable() async throws {
        try writeAuth(access: "opaque-token", lastRefresh: "2026-12-01T00:00:00Z")
        let stale = CodexCredentialSource(paths: paths, transport: ScriptedTransport(), now: {
            Date(timeIntervalSince1970: 1_796_083_200 + 9 * 86_400)  // 2026-12-01 + 9 days
        })
        let error = await credentialError(stale)
        XCTAssertEqual(error, .transient("The ChatGPT token refresh request did not complete."))
        let recent = CodexCredentialSource(paths: paths, transport: ScriptedTransport(), now: {
            Date(timeIntervalSince1970: 1_796_083_200 + 7 * 86_400)
        })
        let cred = try await recent.credential(for: account, forceRefresh: false)
        XCTAssertEqual(cred, .chatGPT(accessToken: "opaque-token", accountID: "acct-1"))
    }

    func testRotationIsWrittenBackPreservingUnknownKeys() async throws {
        try writeAuth(access: access("old", expiresIn: 60),
                      extraTokens: ["login_owner_id": "owner-7", "future_token_field": ["nested": true]],
                      extraRoot: ["other_sessions": [["label": "work"]], "future_root": 42])
        let fresh = access("new", expiresIn: 3600)
        let newID = idToken(account: "acct-claim", plan: "pro")
        let transport = ScriptedTransport([refreshReply(access: fresh, refresh: "rt-new", id: newID)])
        _ = try await source(transport).credential(for: account, forceRefresh: false)

        let doc = try readAuth()
        let tokens = try XCTUnwrap(doc["tokens"] as? [String: Any])
        XCTAssertEqual(tokens["access_token"] as? String, fresh)
        XCTAssertEqual(tokens["refresh_token"] as? String, "rt-new")
        XCTAssertEqual(tokens["id_token"] as? String, newID)
        XCTAssertEqual(tokens["account_id"] as? String, "acct-1")
        XCTAssertEqual(tokens["login_owner_id"] as? String, "owner-7")
        XCTAssertEqual(tokens["future_token_field"] as? [String: Bool], ["nested": true])
        XCTAssertEqual(doc["future_root"] as? Int, 42)
        XCTAssertEqual(doc["other_sessions"] as? [[String: String]], [["label": "work"]])
        XCTAssertEqual(doc["auth_mode"] as? String, "chatgpt")
        XCTAssertTrue(doc["OPENAI_API_KEY"] is NSNull)
        XCTAssertEqual((doc["last_refresh"] as? String).flatMap(CodexTime.parse), clock)

        let attrs = try FileManager.default.attributesOfItem(atPath: authURL.path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: home.path).filter { $0.hasPrefix(".auth-") }
        XCTAssertEqual(leftovers, [])
        XCTAssertEqual(CodexCredentialSource.planAndEmail(paths: paths, account: account).plan, "pro")
    }

    func testPartialReplyKeepsOldRefreshAndIDTokens() async throws {
        try writeAuth(access: access("old", expiresIn: 60))
        let before = try XCTUnwrap(readAuth()["tokens"] as? [String: Any])
        let fresh = access("new", expiresIn: 3600)
        _ = try await source(ScriptedTransport([refreshReply(access: fresh)])).credential(for: account,
                                                                                           forceRefresh: false)
        let tokens = try XCTUnwrap(readAuth()["tokens"] as? [String: Any])
        XCTAssertEqual(tokens["access_token"] as? String, fresh)
        XCTAssertEqual(tokens["refresh_token"] as? String, "rt-old")
        XCTAssertEqual(tokens["id_token"] as? String, before["id_token"] as? String)
    }

    func testIssuerOverrideIsHonouredOnlyForAuthOpenAI() async throws {
        let cases: [(String, String)] = [
            ("https://auth.openai.com/", "https://auth.openai.com/oauth/token"),
            ("https://AUTH.openai.com/tenant", "https://auth.openai.com/tenant/oauth/token"),
            ("https://evil.example", "https://auth.openai.com/oauth/token"),
            ("https://auth.openai.com.evil.example", "https://auth.openai.com/oauth/token"),
            ("http://auth.openai.com", "https://auth.openai.com/oauth/token"),
            ("https://user@auth.openai.com", "https://auth.openai.com/oauth/token"),
            ("https://auth.openai.com:8443", "https://auth.openai.com/oauth/token"),
            ("https://auth.openai.com/../x", "https://auth.openai.com/oauth/token"),
        ]
        for (issuer, expected) in cases {
            try writeAuth(access: access("old", expiresIn: 60),
                          extraTokens: ["oauth_provenance": ["issuer": issuer, "client_id": "app_custom"]])
            let transport = ScriptedTransport([refreshReply(access: access("new", expiresIn: 3600))])
            _ = try await source(transport).credential(for: account, forceRefresh: false)
            let request = try XCTUnwrap(transport.requests.first)
            XCTAssertEqual(request.url.absoluteString, expected, issuer)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: String])
            XCTAssertEqual(body["client_id"], "app_custom", issuer)
        }
    }

    func testHostileClientIDFallsBackToPublicConstant() async throws {
        try writeAuth(access: access("old", expiresIn: 60),
                      extraTokens: ["oauth_provenance": ["issuer": "https://auth.openai.com", "client_id": "a\"b\n"]])
        let transport = ScriptedTransport([refreshReply(access: access("new", expiresIn: 3600))])
        _ = try await source(transport).credential(for: account, forceRefresh: false)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: transport.requests[0].body) as? [String: String])
        XCTAssertEqual(body["client_id"], "app_EMoamEEZ73f0CkXaXp7hrann")
    }

    func testTokensRotatedElsewhereWhileWaitingForLockSkipRefresh() async throws {
        try writeAuth(access: access("old", expiresIn: 60))
        let transport = ScriptedTransport([refreshReply(access: access("ours", expiresIn: 3600))])
        let s = source(transport)
        let held = holdLock("auth.lock")
        let pending = Task { try await s.credential(for: self.account, forceRefresh: false) }
        try await Task.sleep(nanoseconds: 300_000_000)
        let theirs = access("theirs", expiresIn: 3600)
        try writeAuth(access: theirs, refresh: "rt-theirs")
        close(held)
        let cred = try await pending.value
        XCTAssertEqual(cred, .chatGPT(accessToken: theirs, accountID: "acct-1"))
        XCTAssertTrue(transport.requests.isEmpty)
        XCTAssertEqual((try readAuth()["tokens"] as? [String: Any])?["refresh_token"] as? String, "rt-theirs")
        assertLocksFree()
    }

    func testLockHeldTooLongIsTransientWithoutNetwork() async throws {
        try writeAuth(access: access("old", expiresIn: 60))
        let transport = ScriptedTransport([refreshReply(access: access("new", expiresIn: 3600))])
        let held = holdLock("auth.lock")
        let error = await credentialError(source(transport, lockTimeout: 0.2))
        close(held)
        XCTAssertEqual(error, .transient("The Codex login is locked by another process."))
        XCTAssertTrue(transport.requests.isEmpty)
        assertLocksFree()
    }

    func testCommitLockHeldTooLongLeavesFileUntouched() async throws {
        try writeAuth(access: access("old", expiresIn: 60))
        let before = try Data(contentsOf: authURL)
        let transport = ScriptedTransport([refreshReply(access: access("new", expiresIn: 3600))])
        let held = holdLock("auth.json.lock")
        let error = await credentialError(source(transport, lockTimeout: 0.2))
        close(held)
        XCTAssertEqual(error, .transient("The Codex login is locked by another process."))
        XCTAssertEqual(try Data(contentsOf: authURL), before)
        assertLocksFree()
    }

    func testForceRefreshUsesNewerDiskTokenWithoutNetwork() async throws {
        let first = access("first", expiresIn: 3600)
        try writeAuth(access: first)
        let transport = ScriptedTransport()
        let s = source(transport)
        _ = try await s.credential(for: account, forceRefresh: false)
        let second = access("second", expiresIn: 3600)
        try writeAuth(access: second, refresh: "rt-second")
        let cred = try await s.credential(for: account, forceRefresh: true)
        XCTAssertEqual(cred, .chatGPT(accessToken: second, accountID: "acct-1"))
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testForceRefreshRefreshesWhenDiskTokenIsTheRejectedOne() async throws {
        let first = access("first", expiresIn: 3600)
        try writeAuth(access: first)
        let fresh = access("fresh", expiresIn: 3600)
        let transport = ScriptedTransport([refreshReply(access: fresh, refresh: "rt-new")])
        let s = source(transport)
        _ = try await s.credential(for: account, forceRefresh: false)
        let cred = try await s.credential(for: account, forceRefresh: true)
        XCTAssertEqual(cred, .chatGPT(accessToken: fresh, accountID: "acct-1"))
        XCTAssertEqual(transport.requests.count, 1)
        assertLocksFree()
    }

    func testConcurrentCallersShareOneRefresh() async throws {
        try writeAuth(access: access("old", expiresIn: 60))
        let fresh = access("new", expiresIn: 3600)
        let transport = ScriptedTransport([refreshReply(access: fresh, refresh: "rt-new")], delayMillis: 200)
        let s = source(transport)
        let account = self.account
        let results = try await withThrowingTaskGroup(of: Credential.self) { group in
            for _ in 0..<6 { group.addTask { try await s.credential(for: account, forceRefresh: false) } }
            return try await group.reduce(into: [Credential]()) { $0.append($1) }
        }
        XCTAssertEqual(results.count, 6)
        XCTAssertTrue(results.allSatisfy { $0 == .chatGPT(accessToken: fresh, accountID: "acct-1") })
        XCTAssertEqual(transport.requests.count, 1)
        assertLocksFree()
    }

    // MARK: Failures

    func testPermanentFailuresRequireLogin() async throws {
        let cases: [(Int, String)] = [
            (401, #"{"error":"something_else"}"#),
            (401, ""),
            (400, #"{"error":"invalid_grant"}"#),
            (400, #"{"error":{"code":"refresh_token_expired","message":"x"}}"#),
            (403, #"{"error":"REFRESH_TOKEN_REUSED"}"#),
            (400, #"{"code":"refresh_token_invalidated"}"#),
        ]
        for (status, body) in cases {
            try writeAuth(access: access("old", expiresIn: 60))
            let before = try Data(contentsOf: authURL)
            let error = await credentialError(source(ScriptedTransport([.reply(status, body)])))
            guard case .loginRequired = error else { return XCTFail("\(status) \(body) gave \(String(describing: error))") }
            XCTAssertEqual(try Data(contentsOf: authURL), before)
            assertLocksFree()
        }
    }

    func testServerAndTransportFailuresAreTransient() async throws {
        let steps: [ScriptedTransport.Step] = [
            .reply(500, #"{"error":"server_error"}"#),
            .reply(503, ""),
            .reply(400, #"{"error":"invalid_request"}"#),
            .reply(429, #"{"error":"invalid_grant"}"#),
            .fail,
            .reply(200, "not json"),
            .reply(200, #"{"access_token":"has space"}"#),
            .reply(200, #"{"access_token":42}"#),
            .reply(200, #"{"id_token":"not-a-jwt"}"#),
        ]
        for step in steps {
            try writeAuth(access: access("old", expiresIn: 60))
            let before = try Data(contentsOf: authURL)
            let error = await credentialError(source(ScriptedTransport([step])))
            guard case .transient = error else { return XCTFail("\(step) gave \(String(describing: error))") }
            XCTAssertEqual(try Data(contentsOf: authURL), before)
            assertLocksFree()
        }
    }

    func testErrorsNeverQuoteTokensFromTheReply() async throws {
        try writeAuth(access: access("old", expiresIn: 60), refresh: "rt-secret-value")
        let body = #"{"error":"invalid_grant","error_description":"token rt-secret-value is bad"}"#
        let error = await credentialError(source(ScriptedTransport([.reply(400, body)])))
        let text = String(describing: error) + String(reflecting: error)
        XCTAssertFalse(text.contains("rt-secret-value"))
        XCTAssertFalse(text.contains("error_description"))
    }

    // MARK: Account helpers

    func testIsLoggedInAndPlanAndEmail() throws {
        XCTAssertFalse(CodexCredentialSource.isLoggedIn(paths: paths, account: account))
        XCTAssertTrue(CodexCredentialSource.planAndEmail(paths: paths, account: account) == (nil, nil))
        try writeAuth(access: access("a", expiresIn: -3600))
        XCTAssertTrue(CodexCredentialSource.isLoggedIn(paths: paths, account: account))
        let info = CodexCredentialSource.planAndEmail(paths: paths, account: account)
        XCTAssertEqual(info.plan, "plus")
        XCTAssertEqual(info.email, "user@example.com")
    }

    func testPlanAndEmailStripControlCharacters() async throws {
        try writeAuth(access: access("a", expiresIn: 3600))
        var doc = try readAuth()
        var tokens = try XCTUnwrap(doc["tokens"] as? [String: Any])
        tokens["id_token"] = idToken(plan: "pro\u{1B}[31m", email: "a@b.c\n\u{202E}")
        doc["tokens"] = tokens
        try writeRaw(JSONSerialization.data(withJSONObject: doc))
        let info = CodexCredentialSource.planAndEmail(paths: paths, account: account)
        XCTAssertEqual(info.plan, "pro[31m")
        XCTAssertEqual(info.email, "a@b.c")
    }

    func testPrepareHomeIsIdempotentAndKeepsExistingConfig() throws {
        let config = home.appendingPathComponent("config.toml")
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "cli_auth_credentials_store = \"file\"\n")
        let homeMode = try FileManager.default.attributesOfItem(atPath: home.path)[.posixPermissions] as? Int
        XCTAssertEqual(homeMode, 0o700)

        try CodexCredentialSource.prepareHome(paths: paths, account: account)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "cli_auth_credentials_store = \"file\"\n")

        try "model = \"o3\"\n".write(to: config, atomically: true, encoding: .utf8)
        try CodexCredentialSource.prepareHome(paths: paths, account: account)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "model = \"o3\"\n")
    }

    func testPrepareHomeDoesNotFollowAConfigSymlink() throws {
        let config = home.appendingPathComponent("config.toml")
        try FileManager.default.removeItem(at: config)
        let target = root.appendingPathComponent("target.toml")
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: target)
        try CodexCredentialSource.prepareHome(paths: paths, account: account)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }
}

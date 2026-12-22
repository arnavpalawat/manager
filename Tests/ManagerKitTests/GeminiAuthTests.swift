import XCTest
@testable import ManagerKit

/// Answers by URL with scripted replies, in order; the last reply for a URL repeats. Anything
/// unscripted fails as a network error, so no test can reach the real internet.
private final class ScriptedTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [String: [(Int, Data)]] = [:]
    private var log: [OutboundRequest] = []
    var delay: UInt64 = 0

    func on(_ url: String, _ status: Int, _ json: Any) {
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        lock.withLock { replies[url, default: []].append((status, data)) }
    }

    var requests: [OutboundRequest] { lock.withLock { log } }

    func count(_ url: String) -> Int { requests.filter { $0.url.absoluteString == url }.count }

    func send(_ request: OutboundRequest) async throws -> InboundResponse {
        let reply = lock.withLock { () -> (Int, Data)? in
            log.append(request)
            let key = request.url.absoluteString
            guard var queue = replies[key], let first = queue.first else { return nil }
            if queue.count > 1 { queue.removeFirst(); replies[key] = queue }
            return first
        }
        if delay > 0 { try await Task.sleep(nanoseconds: delay) }
        guard let (status, data) = reply else { throw URLError(.notConnectedToInternet) }
        let body = AsyncThrowingStream<Data, Error> { c in
            c.yield(data)
            c.finish()
        }
        return InboundResponse(status: status, headers: HTTPHeaders(), body: body)
    }
}

private final class SleepCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var count: Int { lock.withLock { n } }
    func tick() { lock.withLock { n += 1 } }
}

final class GeminiAuthTests: XCTestCase {
    private let tokenURL = "https://oauth2.googleapis.com/token"
    private let loadURL = "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist"
    private let onboardURL = "https://cloudcode-pa.googleapis.com/v1internal:onboardUser"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let accessToken = "ya29.old-access-token"
    private let refreshToken = "1//0refresh+token/with=chars"

    private var root: URL!
    private var paths: AccountPaths!
    private var account: Account!
    private var transport: ScriptedTransport!
    private var sleeps: SleepCounter!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("gemauth-\(UUID().uuidString)")
        paths = AccountPaths(root: root)
        account = Account(vendor: .gemini, kind: .subscription, label: "Google")
        transport = ScriptedTransport()
        sleeps = SleepCounter()
        try? FileManager.default.createDirectory(at: geminiDir, withIntermediateDirectories: true)
        writeClient(#"{"client_id":"test-client.apps.example","client_secret":"test-client-secret"}"#)
    }

    private func writeClient(_ json: String) {
        try? Data(json.utf8).write(to: GeminiOAuthClient.fileURL(paths: paths))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    // MARK: Helpers

    private var geminiDir: URL { paths.geminiHome(for: account.id).appendingPathComponent(".gemini") }
    private var credsURL: URL { geminiDir.appendingPathComponent("oauth_creds.json") }
    private var projectURL: URL { paths.geminiHome(for: account.id).appendingPathComponent("manager-project.json") }

    private func source() -> GeminiCredentialSource {
        let now = self.now
        let sleeps = self.sleeps!
        return GeminiCredentialSource(paths: paths, transport: transport, now: { now },
                                      sleep: { _ in sleeps.tick() })
    }

    private func writeCreds(expiresIn seconds: TimeInterval, extra: [String: Any] = [:],
                            refresh: Bool = true) throws {
        var json: [String: Any] = [
            "access_token": accessToken,
            "expiry_date": Int64((now.timeIntervalSince1970 + seconds) * 1000),
            "token_type": "Bearer",
            "scope": "https://www.googleapis.com/auth/cloud-platform",
        ]
        if refresh { json["refresh_token"] = refreshToken }
        json.merge(extra) { _, new in new }
        try JSONSerialization.data(withJSONObject: json).write(to: credsURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: credsURL.path)
    }

    private func writeProjectCache(configured: String?, project: String) throws {
        var json: [String: Any] = ["project": project]
        if let configured { json["configured"] = configured }
        try JSONSerialization.data(withJSONObject: json).write(to: projectURL)
    }

    private func scriptRefresh(_ token: String = "ya29.new-access-token") {
        transport.on(tokenURL, 200, ["access_token": token, "expires_in": 3599, "token_type": "Bearer",
                                     "scope": "https://www.googleapis.com/auth/cloud-platform", "id_token": "idt"])
    }

    private func scriptCurrentTier(project: Any? = "managed-proj-1") {
        var json: [String: Any] = ["currentTier": ["id": "free-tier"]]
        if let project { json["cloudaicompanionProject"] = project }
        transport.on(loadURL, 200, json)
    }

    private func json(_ data: Data) -> [String: Any] {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
    }

    private func mode(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int
    }

    private func credentialError(_ account: Account? = nil, force: Bool = false,
                                 file: StaticString = #filePath, line: UInt = #line) async -> CredentialError? {
        do {
            let c = try await source().credential(for: account ?? self.account, forceRefresh: force)
            XCTFail("expected an error, got \(c)", file: file, line: line)
            return nil
        } catch let e as CredentialError {
            return e
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
            return nil
        }
    }

    private func message(_ e: CredentialError?) -> String {
        switch e {
        case .loginRequired(let m)?, .transient(let m)?: return m
        default: return ""
        }
    }

    private func assertNoSecrets(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        for secret in [accessToken, refreshToken, "ya29.new-access-token", "test-client-secret"] {
            XCTAssertFalse(text.contains(secret), "message leaks a secret: \(text)", file: file, line: line)
        }
    }

    // MARK: Tokens

    func testFreshTokenAndCachedProjectAreUsedWithoutNetwork() async throws {
        try writeCreds(expiresIn: 3600)
        try writeProjectCache(configured: nil, project: "managed-proj-1")
        let c = try await source().credential(for: account, forceRefresh: false)
        XCTAssertEqual(c, .geminiOAuth(accessToken: accessToken, projectID: "managed-proj-1"))
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testExpiringTokenIsRefreshedOnceAndFileRewrittenWithUnknownKeysKept() async throws {
        try writeCreds(expiresIn: 120, extra: ["future_field": ["nested": true]])
        scriptRefresh()
        scriptCurrentTier()
        let s = source()
        let first = try await s.credential(for: account, forceRefresh: false)
        let second = try await s.credential(for: account, forceRefresh: false)
        XCTAssertEqual(first, .geminiOAuth(accessToken: "ya29.new-access-token", projectID: "managed-proj-1"))
        XCTAssertEqual(second, first)
        XCTAssertEqual(transport.count(tokenURL), 1)
        XCTAssertEqual(transport.count(loadURL), 1)

        let stored = json(try Data(contentsOf: credsURL))
        XCTAssertEqual(stored["access_token"] as? String, "ya29.new-access-token")
        XCTAssertEqual(stored["refresh_token"] as? String, refreshToken)
        XCTAssertEqual(stored["id_token"] as? String, "idt")
        XCTAssertEqual((stored["future_field"] as? [String: Any])?["nested"] as? Bool, true)
        XCTAssertEqual((stored["expiry_date"] as? NSNumber)?.int64Value,
                       Int64((now.timeIntervalSince1970 + 3599) * 1000))
        XCTAssertNil(stored["expires_in"])
        XCTAssertEqual(mode(credsURL), 0o600)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: geminiDir.path)
        XCTAssertEqual(leftovers, ["oauth_creds.json"])
    }

    func testTokenExpiringJustOutsideTheMarginIsNotRefreshed() async throws {
        try writeCreds(expiresIn: 5 * 60 + 1)
        try writeProjectCache(configured: nil, project: "p-1")
        _ = try await source().credential(for: account, forceRefresh: false)
        XCTAssertEqual(transport.count(tokenURL), 0)
    }

    func testRefreshRequestHasExactBodyAndHeaders() async throws {
        try writeCreds(expiresIn: -10)
        try writeProjectCache(configured: nil, project: "p-1")
        scriptRefresh()
        _ = try await source().credential(for: account, forceRefresh: false)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.url.absoluteString, tokenURL)
        XCTAssertEqual(request.headers.fields, [HTTPHeaders.Field(name: "Content-Type",
                                                                   value: "application/x-www-form-urlencoded")])
        XCTAssertEqual(String(decoding: request.body, as: UTF8.self),
                       "refresh_token=1%2F%2F0refresh%2Btoken%2Fwith%3Dchars"
                       + "&client_id=test-client.apps.example"
                       + "&client_secret=test-client-secret&grant_type=refresh_token")
    }

    func testRefreshWithoutTheClientFileAsksForItAndSendsNothing() async throws {
        try writeCreds(expiresIn: 60)
        try writeProjectCache(configured: nil, project: "p-1")
        for contents in [nil, "not json", #"{"client_id":"only-an-id"}"#,
                         #"{"client_id":"bad id\nvalue","client_secret":"test-client-secret"}"#] {
            try? FileManager.default.removeItem(at: GeminiOAuthClient.fileURL(paths: paths))
            if let contents { writeClient(contents) }
            do {
                _ = try await source().credential(for: account, forceRefresh: false)
                XCTFail("expected loginRequired")
            } catch let error as CredentialError {
                guard case .loginRequired(let message) = error else { return XCTFail("got \(error)") }
                XCTAssertTrue(message.contains(GeminiOAuthClient.fileName))
                assertNoSecrets(message)
            }
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testClientFileBehindASymlinkIsRefused() throws {
        let real = root.appendingPathComponent("elsewhere.json")
        try Data(#"{"client_id":"test-client.apps.example","client_secret":"test-client-secret"}"#.utf8).write(to: real)
        let url = GeminiOAuthClient.fileURL(paths: paths)
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: real)
        XCTAssertNil(GeminiOAuthClient.load(paths: paths))
    }

    func testConcurrentCallersTriggerASingleRefreshAndLookup() async throws {
        try writeCreds(expiresIn: 0)
        scriptRefresh()
        scriptCurrentTier()
        transport.delay = 50_000_000
        let s = source()
        let account = self.account!
        let results = try await withThrowingTaskGroup(of: Credential.self) { group in
            for _ in 0..<12 { group.addTask { try await s.credential(for: account, forceRefresh: false) } }
            return try await group.reduce(into: [Credential]()) { $0.append($1) }
        }
        XCTAssertEqual(results.count, 12)
        XCTAssertTrue(results.allSatisfy { $0 == .geminiOAuth(accessToken: "ya29.new-access-token",
                                                               projectID: "managed-proj-1") })
        XCTAssertEqual(transport.count(tokenURL), 1)
        XCTAssertEqual(transport.count(loadURL), 1)
    }

    func testForceRefreshRefreshesAFreshTokenAndRedoesProjectLookup() async throws {
        try writeCreds(expiresIn: 3600)
        try writeProjectCache(configured: nil, project: "stale-proj")
        scriptRefresh()
        scriptCurrentTier(project: "managed-proj-2")
        let c = try await source().credential(for: account, forceRefresh: true)
        XCTAssertEqual(c, .geminiOAuth(accessToken: "ya29.new-access-token", projectID: "managed-proj-2"))
        XCTAssertEqual(transport.count(tokenURL), 1)
        XCTAssertEqual(json(try Data(contentsOf: projectURL))["project"] as? String, "managed-proj-2")
    }

    func testInvalidGrantRequiresLoginForBothStatusCodes() async throws {
        for status in [400, 401] {
            try writeCreds(expiresIn: 0)
            transport = ScriptedTransport()
            transport.on(tokenURL, status, ["error": "invalid_grant", "error_description": "Token has been revoked."])
            let e = await credentialError()
            guard case .loginRequired? = e else { return XCTFail("status \(status): \(String(describing: e))") }
            assertNoSecrets(message(e))
        }
    }

    func testServerErrorsAndNetworkFailuresDuringRefreshAreTransient() async throws {
        try writeCreds(expiresIn: 0)
        transport.on(tokenURL, 503, ["error": "backendError"])
        let e = await credentialError()
        guard case .transient? = e else { return XCTFail("\(String(describing: e))") }
        assertNoSecrets(message(e))

        transport = ScriptedTransport()
        let offline = await credentialError()
        guard case .transient? = offline else { return XCTFail("\(String(describing: offline))") }
    }

    func testOtherClientErrorOnRefreshIsTransientNotLoginRequired() async throws {
        try writeCreds(expiresIn: 0)
        transport.on(tokenURL, 400, ["error": "invalid_request"])
        guard case .transient? = await credentialError() else { return XCTFail() }
    }

    func testRefreshReplyWithoutUsableTokenIsTransient() async throws {
        try writeCreds(expiresIn: 0)
        transport.on(tokenURL, 200, ["access_token": "bad token\r\nX-Injected: 1", "expires_in": 3600])
        guard case .transient? = await credentialError() else { return XCTFail() }
        XCTAssertEqual(json(try Data(contentsOf: credsURL))["access_token"] as? String, accessToken)
    }

    func testExpiredTokenWithoutRefreshTokenRequiresLogin() async throws {
        try writeCreds(expiresIn: 0, refresh: false)
        guard case .loginRequired? = await credentialError() else { return XCTFail() }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    // MARK: Credentials file

    func testMissingCredentialsFileIsMissing() async {
        let e = await credentialError()
        XCTAssertEqual(e, .missing)
    }

    func testSymlinkedCredentialsFileIsRefused() async throws {
        let elsewhere = root.appendingPathComponent("elsewhere.json")
        try JSONSerialization.data(withJSONObject: ["access_token": "a", "refresh_token": "r",
                                                    "expiry_date": 9_999_999_999_999]).write(to: elsewhere)
        try FileManager.default.createSymbolicLink(at: credsURL, withDestinationURL: elsewhere)
        guard case .loginRequired? = await credentialError() else { return XCTFail() }
        XCTAssertFalse(GeminiCredentialSource.isLoggedIn(paths: paths, account: account))
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testOversizedAndDamagedCredentialsFilesAreRefused() async throws {
        try Data(repeating: 0x20, count: 64 * 1024 + 1).write(to: credsURL)
        guard case .loginRequired? = await credentialError() else { return XCTFail("oversized") }
        try Data("{not json".utf8).write(to: credsURL)
        guard case .loginRequired? = await credentialError() else { return XCTFail("damaged") }
        try Data("[1,2]".utf8).write(to: credsURL)
        guard case .loginRequired? = await credentialError() else { return XCTFail("array") }
    }

    func testMissingOptionalFieldsAreTolerated() async throws {
        try JSONSerialization.data(withJSONObject: ["refresh_token": refreshToken]).write(to: credsURL)
        try writeProjectCache(configured: nil, project: "p-1")
        scriptRefresh()
        let c = try await source().credential(for: account, forceRefresh: false)
        XCTAssertEqual(c, .geminiOAuth(accessToken: "ya29.new-access-token", projectID: "p-1"))
    }

    func testWrongVendorOrKindIsMissingWithoutTouchingDisk() async throws {
        try writeCreds(expiresIn: 3600)
        let others: [(Vendor, AccountKind)] = [(.claude, .subscription), (.openai, .subscription), (.gemini, .apiKey)]
        for (vendor, kind) in others {
            var other = account!
            other.vendor = vendor
            other.kind = kind
            let e = await credentialError(other)
            XCTAssertEqual(e, .missing)
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testIsLoggedInNeedsARefreshToken() throws {
        XCTAssertFalse(GeminiCredentialSource.isLoggedIn(paths: paths, account: account))
        try writeCreds(expiresIn: 0, refresh: false)
        XCTAssertFalse(GeminiCredentialSource.isLoggedIn(paths: paths, account: account))
        try writeCreds(expiresIn: 0)
        XCTAssertTrue(GeminiCredentialSource.isLoggedIn(paths: paths, account: account))
    }

    func testEmailReadsTheActiveGoogleAccountAndRejectsJunk() throws {
        let url = geminiDir.appendingPathComponent("google_accounts.json")
        XCTAssertNil(GeminiCredentialSource.email(paths: paths, account: account))
        try Data(#"{"active":"someone@example.com","old":[]}"#.utf8).write(to: url)
        XCTAssertEqual(GeminiCredentialSource.email(paths: paths, account: account), "someone@example.com")
        try Data(#"{"active":"a@b.c\u001b[31m"}"#.utf8).write(to: url)
        XCTAssertNil(GeminiCredentialSource.email(paths: paths, account: account))
        try Data(#"{"active":null}"#.utf8).write(to: url)
        XCTAssertNil(GeminiCredentialSource.email(paths: paths, account: account))
        try FileManager.default.removeItem(at: url)
        let target = root.appendingPathComponent("target.json")
        try Data(#"{"active":"x@y.z"}"#.utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        XCTAssertNil(GeminiCredentialSource.email(paths: paths, account: account))
    }

    // MARK: Project lookup

    func testLoadCodeAssistStringProjectAndRequestShape() async throws {
        try writeCreds(expiresIn: 3600)
        account.projectID = "my-proj-123"
        scriptCurrentTier(project: "server-proj")
        let c = try await source().credential(for: account, forceRefresh: false)
        XCTAssertEqual(c, .geminiOAuth(accessToken: accessToken, projectID: "server-proj"))
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.headers["Authorization"], "Bearer " + accessToken)
        XCTAssertEqual(request.headers["Content-Type"], "application/json")
        let body = json(request.body)
        XCTAssertEqual(body["cloudaicompanionProject"] as? String, "my-proj-123")
        let metadata = try XCTUnwrap(body["metadata"] as? [String: String])
        XCTAssertEqual(metadata, ["ideType": "IDE_UNSPECIFIED", "platform": "PLATFORM_UNSPECIFIED",
                                  "pluginType": "GEMINI", "duetProject": "my-proj-123"])
        XCTAssertEqual(mode(projectURL), 0o600)
    }

    func testLoadCodeAssistObjectProjectAndOmittedProjectFields() async throws {
        try writeCreds(expiresIn: 3600)
        scriptCurrentTier(project: ["id": "obj-proj", "name": "Obj"])
        let c = try await source().credential(for: account, forceRefresh: false)
        XCTAssertEqual(c, .geminiOAuth(accessToken: accessToken, projectID: "obj-proj"))
        let body = json(try XCTUnwrap(transport.requests.first).body)
        XCTAssertNil(body["cloudaicompanionProject"])
        XCTAssertNil((body["metadata"] as? [String: Any])?["duetProject"])
    }

    func testPaidAccountWithoutProjectIDIsToldToSetOne() async throws {
        try writeCreds(expiresIn: 3600)
        transport.on(loadURL, 200, ["currentTier": ["id": "standard-tier"]])
        let e = await credentialError()
        guard case .loginRequired? = e else { return XCTFail("\(String(describing: e))") }
        XCTAssertTrue(message(e).contains("project id"))
        assertNoSecrets(message(e))

        account.projectID = "paid-proj"
        let c = try await source().credential(for: account, forceRefresh: false)
        XCTAssertEqual(c, .geminiOAuth(accessToken: accessToken, projectID: "paid-proj"))
    }

    func testServerProjectWithHostileCharactersIsIgnored() async throws {
        try writeCreds(expiresIn: 3600)
        scriptCurrentTier(project: "evil\",\"x\":\"y")
        guard case .loginRequired? = await credentialError() else { return XCTFail() }
    }

    func testInvalidOrNumericConfiguredProjectIsRejectedBeforeNetwork() async throws {
        try writeCreds(expiresIn: 3600)
        for bad in ["proj\"; rm", "123456789012"] {
            account.projectID = bad
            guard case .loginRequired? = await credentialError() else { return XCTFail(bad) }
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testOnboardingPollsTheOperationUntilDone() async throws {
        try writeCreds(expiresIn: 3600)
        transport.on(loadURL, 200, ["allowedTiers": [["id": "legacy-tier"], ["id": "free-tier", "isDefault": true]]])
        transport.on(onboardURL, 200, ["name": "operations/abc-1", "done": false])
        let opURL = "https://cloudcode-pa.googleapis.com/v1internal/operations/abc-1"
        transport.on(opURL, 200, ["name": "operations/abc-1", "done": false])
        transport.on(opURL, 200, ["name": "operations/abc-1", "done": true,
                                  "response": ["cloudaicompanionProject": ["id": "fresh-proj", "name": "F"]]])
        let c = try await source().credential(for: account, forceRefresh: false)
        XCTAssertEqual(c, .geminiOAuth(accessToken: accessToken, projectID: "fresh-proj"))
        XCTAssertEqual(sleeps.count, 2)
        XCTAssertEqual(transport.count(opURL), 2)
        let poll = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(poll.method, "GET")
        XCTAssertEqual(poll.headers["Authorization"], "Bearer " + accessToken)

        let onboard = json(try XCTUnwrap(transport.requests.first { $0.url.absoluteString == onboardURL }).body)
        XCTAssertEqual(onboard["tierId"] as? String, "free-tier")
        XCTAssertNil(onboard["cloudaicompanionProject"])
        XCTAssertNil((onboard["metadata"] as? [String: Any])?["duetProject"])
    }

    func testOnboardingNonFreeTierSendsConfiguredProjectAndFallsBackToLegacy() async throws {
        try writeCreds(expiresIn: 3600)
        account.projectID = "team-proj"
        transport.on(loadURL, 200, ["allowedTiers": [["id": "standard-tier"]]])
        transport.on(onboardURL, 200, ["done": true, "response": [:]])
        let c = try await source().credential(for: account, forceRefresh: false)
        XCTAssertEqual(c, .geminiOAuth(accessToken: accessToken, projectID: "team-proj"))
        let onboard = json(try XCTUnwrap(transport.requests.last).body)
        XCTAssertEqual(onboard["tierId"] as? String, "legacy-tier")
        XCTAssertEqual(onboard["cloudaicompanionProject"] as? String, "team-proj")
        XCTAssertEqual((onboard["metadata"] as? [String: Any])?["duetProject"] as? String, "team-proj")
        XCTAssertEqual(sleeps.count, 0)
    }

    func testOnboardingGivesUpAfterTwoMinutesOfPolling() async throws {
        try writeCreds(expiresIn: 3600)
        transport.on(loadURL, 200, ["allowedTiers": [["id": "free-tier", "isDefault": true]]])
        transport.on(onboardURL, 200, ["name": "operations/slow", "done": false])
        transport.on("https://cloudcode-pa.googleapis.com/v1internal/operations/slow", 200, ["done": false])
        guard case .transient? = await credentialError() else { return XCTFail() }
        XCTAssertEqual(sleeps.count, 24)
        XCTAssertFalse(FileManager.default.fileExists(atPath: projectURL.path))
    }

    func testHostileOperationNamesAreNotFollowed() async throws {
        try writeCreds(expiresIn: 3600)
        for name in ["../../evil", "operations/x?alt=y", "/operations/x", "operations/a b", "//evil.com/x"] {
            transport = ScriptedTransport()
            transport.on(loadURL, 200, ["allowedTiers": [["id": "free-tier", "isDefault": true]]])
            transport.on(onboardURL, 200, ["name": name, "done": false])
            guard case .transient? = await credentialError() else { return XCTFail(name) }
            XCTAssertEqual(transport.requests.count, 2, name)
        }
    }

    func testValidationRequiredSurfacesTheVerificationURL() async throws {
        try writeCreds(expiresIn: 3600)
        let link = "https://accounts.google.com/signin/continue?sarp=1"
        transport.on(loadURL, 200, ["ineligibleTiers": [["reasonCode": "VALIDATION_REQUIRED",
                                                         "reasonMessage": "Verify your account",
                                                         "validationUrl": link]]])
        let e = await credentialError()
        guard case .loginRequired(let text)? = e else { return XCTFail("\(String(describing: e))") }
        XCTAssertTrue(text.contains(link))
        XCTAssertEqual(transport.count(onboardURL), 0)
    }

    func testValidationRequiredWithUnsafeURLLeavesTheURLOut() async throws {
        try writeCreds(expiresIn: 3600)
        transport.on(loadURL, 200, ["ineligibleTiers": [["reasonCode": "VALIDATION_REQUIRED",
                                                         "validationUrl": "javascript:alert(1)"]]])
        let e = await credentialError()
        guard case .loginRequired(let text)? = e else { return XCTFail() }
        XCTAssertFalse(text.contains("javascript"))
    }

    func testSetupRejectionOfAFileTokenTriggersOneRefreshAndRetry() async throws {
        try writeCreds(expiresIn: 3600)
        transport.on(loadURL, 401, ["error": ["code": 401]])
        scriptCurrentTier(project: "after-retry")
        scriptRefresh()
        let c = try await source().credential(for: account, forceRefresh: false)
        XCTAssertEqual(c, .geminiOAuth(accessToken: "ya29.new-access-token", projectID: "after-retry"))
        XCTAssertEqual(transport.count(tokenURL), 1)
        XCTAssertEqual(transport.count(loadURL), 2)
    }

    func testSetupRejectionAfterARefreshRequiresLogin() async throws {
        try writeCreds(expiresIn: 0)
        scriptRefresh()
        transport.on(loadURL, 401, ["error": ["code": 401]])
        let e = await credentialError()
        guard case .loginRequired? = e else { return XCTFail("\(String(describing: e))") }
        XCTAssertEqual(transport.count(tokenURL), 1)
    }

    func testSetupServerErrorIsTransientAndNotCached() async throws {
        try writeCreds(expiresIn: 3600)
        transport.on(loadURL, 500, ["error": "boom"])
        guard case .transient? = await credentialError() else { return XCTFail() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: projectURL.path))
    }

    // MARK: Project cache

    func testProjectCacheFileIsReusedByANewInstance() async throws {
        try writeCreds(expiresIn: 3600)
        scriptCurrentTier(project: "cached-proj")
        _ = try await source().credential(for: account, forceRefresh: false)
        let again = try await source().credential(for: account, forceRefresh: false)
        XCTAssertEqual(again, .geminiOAuth(accessToken: accessToken, projectID: "cached-proj"))
        XCTAssertEqual(transport.count(loadURL), 1)
        XCTAssertEqual(mode(projectURL), 0o600)
    }

    func testProjectCacheIsInvalidatedWhenTheAccountProjectChanges() async throws {
        try writeCreds(expiresIn: 3600)
        try writeProjectCache(configured: nil, project: "old-proj")
        scriptCurrentTier(project: nil)
        account.projectID = "new-proj"
        let s = source()
        let c = try await s.credential(for: account, forceRefresh: false)
        XCTAssertEqual(c, .geminiOAuth(accessToken: accessToken, projectID: "new-proj"))
        XCTAssertEqual(transport.count(loadURL), 1)
        let stored = json(try Data(contentsOf: projectURL))
        XCTAssertEqual(stored["configured"] as? String, "new-proj")
        _ = try await s.credential(for: account, forceRefresh: false)
        XCTAssertEqual(transport.count(loadURL), 1)
    }

    func testTamperedProjectCacheIsIgnored() async throws {
        try writeCreds(expiresIn: 3600)
        try writeProjectCache(configured: nil, project: "bad\nproj")
        scriptCurrentTier(project: "real-proj")
        let c = try await source().credential(for: account, forceRefresh: false)
        XCTAssertEqual(c, .geminiOAuth(accessToken: accessToken, projectID: "real-proj"))
    }
}

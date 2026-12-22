import XCTest
@testable import ManagerKit

/// A scripted delegate that records which accounts it was asked about.
private final class RecordingSource: CredentialSource, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(UUID, Bool)] = []
    let reply: Credential

    init(_ reply: Credential) { self.reply = reply }

    var recorded: [(UUID, Bool)] {
        lock.lock(); defer { lock.unlock() }
        return calls
    }

    func credential(for account: Account, forceRefresh: Bool) async throws -> Credential {
        lock.withLock { calls.append((account.id, forceRefresh)) }
        return reply
    }
}

/// A secret store whose reads fail the way a damaged file would.
private struct FailingSecretStore: SecretStore {
    let error: Error
    func secret(for account: UUID) throws -> String? { throw error }
    func setSecret(_ secret: String, for account: UUID) throws { throw error }
    func removeSecret(for account: UUID) throws {}
}

final class StoredCredentialsTests: XCTestCase {
    let secret = "sk-ant-oat01-TOPSECRET_abcdefghijklmnop"

    private func expectError(_ expected: CredentialError? = nil, _ body: () async throws -> Credential,
                             file: StaticString = #filePath, line: UInt = #line) async -> CredentialError? {
        do {
            _ = try await body()
            XCTFail("expected an error", file: file, line: line)
            return nil
        } catch {
            let ce = error as? CredentialError
            XCTAssertNotNil(ce, "unexpected error type", file: file, line: line)
            if let expected { XCTAssertEqual(ce, expected, file: file, line: line) }
            XCTAssertFalse("\(error)".contains("TOPSECRET"), file: file, line: line)
            XCTAssertFalse(error.localizedDescription.contains("TOPSECRET"), file: file, line: line)
            return ce
        }
    }

    // MARK: StoredCredentialSource

    func testEveryPastedVendorKindMapsToItsCredential() async throws {
        let mem = InMemorySecretStore()
        let source = StoredCredentialSource(secrets: mem)
        let cases: [(Vendor, AccountKind, Credential)] = [
            (.claude, .subscription, .claudeOAuth(token: secret)),
            (.claude, .apiKey, .claudeKey(secret)),
            (.openai, .apiKey, .openAIKey(secret)),
            (.gemini, .apiKey, .geminiKey(secret)),
        ]
        for (vendor, kind, expected) in cases {
            let account = Account(vendor: vendor, kind: kind, label: "A")
            try mem.setSecret(secret, for: account.id)
            let got = try await source.credential(for: account, forceRefresh: false)
            XCTAssertEqual(got, expected, "\(vendor) \(kind)")
        }
    }

    func testCLILoginKindsAreMissingEvenWithAStoredSecret() async throws {
        let mem = InMemorySecretStore()
        let source = StoredCredentialSource(secrets: mem)
        for vendor in [Vendor.openai, .gemini] {
            let account = Account(vendor: vendor, kind: .subscription, label: "Login")
            try mem.setSecret(secret, for: account.id)
            _ = await expectError(.missing) { try await source.credential(for: account, forceRefresh: false) }
            _ = await expectError(.missing) { try await source.credential(for: account, forceRefresh: true) }
        }
    }

    func testMissingSecretThrowsMissing() async {
        let source = StoredCredentialSource(secrets: InMemorySecretStore())
        for vendor in Vendor.allCases {
            let account = Account(vendor: vendor, kind: .apiKey, label: "Empty")
            _ = await expectError(.missing) { try await source.credential(for: account, forceRefresh: false) }
        }
    }

    func testForceRefreshAsksForANewSecretNamingTheLabelOnly() async throws {
        let mem = InMemorySecretStore()
        let account = Account(vendor: .claude, kind: .subscription, label: "Work Max")
        try mem.setSecret(secret, for: account.id)
        let err = await expectError { try await StoredCredentialSource(secrets: mem).credential(for: account, forceRefresh: true) }
        guard case .loginRequired(let message)? = err else { return XCTFail("expected loginRequired") }
        XCTAssertTrue(message.contains("Work Max"))
        XCTAssertFalse(message.contains("TOPSECRET"))
    }

    func testUnsafeSecretFileAsksForTheSecretAgain() async {
        let source = StoredCredentialSource(secrets: FailingSecretStore(error: SecretStoreError.insecureFile))
        let account = Account(vendor: .openai, kind: .apiKey, label: "Shared Mac")
        let err = await expectError { try await source.credential(for: account, forceRefresh: false) }
        guard case .loginRequired(let message)? = err else { return XCTFail("expected loginRequired") }
        XCTAssertTrue(message.contains("Shared Mac"))
    }

    func testOtherReadFailuresAreTransientAndCarryNoDetail() async {
        let leaky = NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "TOPSECRET leaked"])
        let source = StoredCredentialSource(secrets: FailingSecretStore(error: leaky))
        let account = Account(vendor: .gemini, kind: .apiKey, label: "G")
        let err = await expectError { try await source.credential(for: account, forceRefresh: false) }
        guard case .transient? = err else { return XCTFail("expected transient") }
    }

    func testRealFileStoreFeedsTheSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("creds-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let files = FileSecretStore(paths: AccountPaths(root: root))
        let account = Account(vendor: .claude, kind: .apiKey, label: "K")
        try files.setSecret(secret + "\n", for: account.id)
        let got = try await StoredCredentialSource(secrets: files).credential(for: account, forceRefresh: false)
        XCTAssertEqual(got, .claudeKey(secret))
    }

    // MARK: CredentialResolver

    func testResolverRoutesEachKindToItsDelegate() async throws {
        let stored = RecordingSource(.claudeKey("s"))
        let codex = RecordingSource(.chatGPT(accessToken: "c", accountID: "acct"))
        let gemini = RecordingSource(.geminiOAuth(accessToken: "g", projectID: "p"))
        let resolver = CredentialResolver(stored: stored, codex: codex, gemini: gemini)

        let chatGPT = Account(vendor: .openai, kind: .subscription, label: "ChatGPT")
        let google = Account(vendor: .gemini, kind: .subscription, label: "Google")
        let pasted = [Account(vendor: .claude, kind: .subscription, label: "a"),
                      Account(vendor: .claude, kind: .apiKey, label: "b"),
                      Account(vendor: .openai, kind: .apiKey, label: "c"),
                      Account(vendor: .gemini, kind: .apiKey, label: "d")]

        let c1 = try await resolver.credential(for: chatGPT, forceRefresh: true)
        XCTAssertEqual(c1, codex.reply)
        let c2 = try await resolver.credential(for: google, forceRefresh: false)
        XCTAssertEqual(c2, gemini.reply)
        for a in pasted {
            let c = try await resolver.credential(for: a, forceRefresh: false)
            XCTAssertEqual(c, stored.reply)
        }

        XCTAssertEqual(codex.recorded.map(\.0), [chatGPT.id])
        XCTAssertEqual(codex.recorded.map(\.1), [true])
        XCTAssertEqual(gemini.recorded.map(\.0), [google.id])
        XCTAssertEqual(stored.recorded.map(\.0), pasted.map(\.id))
    }

    func testResolverWithoutDelegatesReportsMissing() async {
        let stored = RecordingSource(.claudeKey("s"))
        let resolver = CredentialResolver(stored: stored, codex: nil, gemini: nil)
        _ = await expectError(.missing) {
            try await resolver.credential(for: Account(vendor: .openai, kind: .subscription, label: "x"), forceRefresh: false)
        }
        _ = await expectError(.missing) {
            try await resolver.credential(for: Account(vendor: .gemini, kind: .subscription, label: "y"), forceRefresh: false)
        }
        XCTAssertTrue(stored.recorded.isEmpty)
    }

    func testResolverPassesDelegateErrorsThrough() async {
        let resolver = CredentialResolver(stored: StoredCredentialSource(secrets: InMemorySecretStore()),
                                          codex: nil, gemini: nil)
        _ = await expectError(.missing) {
            try await resolver.credential(for: Account(vendor: .claude, kind: .apiKey, label: "z"), forceRefresh: false)
        }
    }

    // MARK: SecretShape

    func testShapeAcceptsEachVendorsFormat() {
        XCTAssertTrue(SecretShape.looksValid("sk-ant-oat01-abcdefghijklmnopqrstuvwxyz", vendor: .claude, kind: .subscription))
        XCTAssertTrue(SecretShape.looksValid("sk-ant-api03-abcdefghijklmnopqrstuvwxyz", vendor: .claude, kind: .apiKey))
        XCTAssertTrue(SecretShape.looksValid("sk-proj-abcdefghijklmnopqrstuvwxyz_0123", vendor: .openai, kind: .apiKey))
        XCTAssertTrue(SecretShape.looksValid("AIzaSyA1234567890abcdefghijklmnopqrstu", vendor: .gemini, kind: .apiKey))
        XCTAssertTrue(SecretShape.looksValid("  sk-ant-api03-abcdefghijklmnopqrstuvwxyz\n", vendor: .claude, kind: .apiKey))
    }

    func testShapeCatchesTheWrongPaste() {
        let oat = "sk-ant-oat01-abcdefghijklmnopqrstuvwxyz"
        let api = "sk-ant-api03-abcdefghijklmnopqrstuvwxyz"
        let openai = "sk-proj-abcdefghijklmnopqrstuvwxyz_0123"
        XCTAssertFalse(SecretShape.looksValid(api, vendor: .claude, kind: .subscription))
        XCTAssertFalse(SecretShape.looksValid(oat, vendor: .claude, kind: .apiKey))
        XCTAssertFalse(SecretShape.looksValid(api, vendor: .openai, kind: .apiKey))
        XCTAssertFalse(SecretShape.looksValid(openai, vendor: .claude, kind: .apiKey))
        XCTAssertFalse(SecretShape.looksValid(openai + "-way-too-long-for-a-gemini-key-0123456789", vendor: .gemini, kind: .apiKey))
        XCTAssertFalse(SecretShape.looksValid("AIzaShort", vendor: .gemini, kind: .apiKey))
    }

    func testShapeRejectsJunkAndCLILoginKinds() {
        XCTAssertFalse(SecretShape.looksValid("", vendor: .claude, kind: .apiKey))
        XCTAssertFalse(SecretShape.looksValid("sk-ant-api03-abc def ghijklmnopqrstuvw", vendor: .claude, kind: .apiKey))
        XCTAssertFalse(SecretShape.looksValid("sk-ant-api03-abcdef\nghijklmnopqrstuvw", vendor: .claude, kind: .apiKey))
        XCTAssertFalse(SecretShape.looksValid("sk-ant-api03-ábcdefghijklmnopqrstuvw", vendor: .claude, kind: .apiKey))
        XCTAssertFalse(SecretShape.looksValid("sk-ant-api", vendor: .claude, kind: .apiKey))
        XCTAssertFalse(SecretShape.looksValid("sk-proj-abcdefghijklmnopqrstuvwxyz_0123", vendor: .openai, kind: .subscription))
        XCTAssertFalse(SecretShape.looksValid("AIzaSyA1234567890abcdefghijklmnopqrstu", vendor: .gemini, kind: .subscription))
    }
}

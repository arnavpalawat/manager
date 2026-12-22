import Foundation

// MARK: Stored secrets

/// Credentials for accounts whose secret the user pasted: Claude subscription tokens and API
/// keys for all three vendors. ChatGPT and Google logins live in their CLIs' own files and are
/// served by other sources (see `CredentialResolver`).
public struct StoredCredentialSource: CredentialSource {
    public let secrets: SecretStore

    public init(secrets: SecretStore) { self.secrets = secrets }

    public func credential(for account: Account, forceRefresh: Bool) async throws -> Credential {
        guard let make = Self.constructor(vendor: account.vendor, kind: account.kind) else {
            throw CredentialError.missing
        }
        // A pasted secret cannot be refreshed: if the vendor rejected it, only a new one helps.
        if forceRefresh {
            throw CredentialError.loginRequired(
                "The saved \(Self.noun(account)) for \(account.label) was rejected; paste a new one.")
        }
        let secret: String?
        do {
            secret = try secrets.secret(for: account.id)
        } catch SecretStoreError.insecureFile {
            throw CredentialError.loginRequired(
                "The saved \(Self.noun(account)) for \(account.label) has unsafe file permissions; save it again.")
        } catch {
            throw CredentialError.transient("Could not read the saved \(Self.noun(account)) for \(account.label).")
        }
        guard let secret, !secret.isEmpty else { throw CredentialError.missing }
        return make(secret)
    }

    private static func constructor(vendor: Vendor, kind: AccountKind) -> ((String) -> Credential)? {
        switch (vendor, kind) {
        case (.claude, .subscription): return { .claudeOAuth(token: $0) }
        case (.claude, .apiKey): return { .claudeKey($0) }
        case (.openai, .apiKey): return { .openAIKey($0) }
        case (.gemini, .apiKey): return { .geminiKey($0) }
        case (.openai, .subscription), (.gemini, .subscription): return nil
        }
    }

    private static func noun(_ account: Account) -> String {
        account.kind == .subscription ? "token" : "API key"
    }
}

// MARK: Routing between sources

/// The one `CredentialSource` the gateway uses. ChatGPT logins go to the Codex source and
/// Google logins to the Gemini source; everything else is a pasted secret. A delegate that is
/// not configured (nil) reports the account as having no credential.
public struct CredentialResolver: CredentialSource {
    public let stored: CredentialSource
    public let codex: CredentialSource?
    public let gemini: CredentialSource?

    public init(stored: CredentialSource, codex: CredentialSource?, gemini: CredentialSource?) {
        self.stored = stored
        self.codex = codex
        self.gemini = gemini
    }

    public func credential(for account: Account, forceRefresh: Bool) async throws -> Credential {
        let source: CredentialSource?
        switch (account.vendor, account.kind) {
        case (.openai, .subscription): source = codex
        case (.gemini, .subscription): source = gemini
        default: source = stored
        }
        guard let source else { throw CredentialError.missing }
        return try await source.credential(for: account, forceRefresh: forceRefresh)
    }
}

// MARK: Paste check

/// Catches the common mistake of pasting the wrong thing into the add-account form, such as an
/// Anthropic key into an OpenAI account or a subscription token where an API key belongs.
///
/// Advisory only: the UI shows a warning but still lets the user save, because vendors change
/// their key formats and a false "invalid" must never lock someone out. The real check is the
/// vendor's answer to the first request.
public enum SecretShape {
    public static func looksValid(_ secret: String, vendor: Vendor, kind: AccountKind) -> Bool {
        let s = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isTokenText(s) else { return false }
        switch (vendor, kind) {
        case (.claude, .subscription):
            return s.hasPrefix("sk-ant-oat") && s.count >= 20
        case (.claude, .apiKey):
            return s.hasPrefix("sk-ant-api") && s.count >= 20
        case (.openai, .apiKey):
            // Anthropic keys also start with "sk-"; they are the likeliest wrong paste here.
            return s.hasPrefix("sk-") && !s.hasPrefix("sk-ant-") && s.count >= 20
        case (.gemini, .apiKey):
            return (30...60).contains(s.count)
        case (.openai, .subscription), (.gemini, .subscription):
            // These are CLI logins; there is nothing to paste.
            return false
        }
    }

    /// Every vendor's keys and tokens use only ASCII letters, digits, `_` and `-`.
    private static func isTokenText(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-")
        }
    }
}

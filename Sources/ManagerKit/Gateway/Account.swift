import Foundation

/// Who serves a request. Claude Code only ever speaks Anthropic's Messages format; the gateway
/// passes it through for `.claude` and translates it for the other two.
public enum Vendor: String, Codable, CaseIterable, Sendable {
    case claude, openai, gemini

    public var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .openai: return "OpenAI"
        case .gemini: return "Gemini"
        }
    }
}

/// How an account pays: a subscription login made once through the vendor's own CLI, or a
/// pay-as-you-go API key pasted by the user.
public enum AccountKind: String, Codable, Sendable {
    case subscription, apiKey
}

/// One login or key the gateway can route to. Holds no secret: tokens and keys live in a
/// `SecretStore` or in the vendor CLI's own files under `AccountPaths`, never in this JSON.
public struct Account: Codable, Hashable, Identifiable, Sendable {
    public static let maxLabelLength = 40

    public var id: UUID
    public var vendor: Vendor
    public var kind: AccountKind
    public var label: String
    public var enabled: Bool
    /// Google Cloud project for Gemini logins that need one (paid and Workspace accounts).
    /// Free-tier logins leave it nil and use the project Google assigns during onboarding.
    public var projectID: String?

    public init(id: UUID = UUID(), vendor: Vendor, kind: AccountKind, label: String,
                enabled: Bool = true, projectID: String? = nil) {
        self.id = id
        self.vendor = vendor
        self.kind = kind
        self.label = Account.cleanLabel(label)
        self.enabled = enabled
        self.projectID = projectID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        vendor = try c.decode(Vendor.self, forKey: .vendor)
        kind = try c.decode(AccountKind.self, forKey: .kind)
        label = Account.cleanLabel(try c.decodeIfPresent(String.self, forKey: .label) ?? "")
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        projectID = try c.decodeIfPresent(String.self, forKey: .projectID)
    }

    /// Labels are shown in menus and written to the pane status line, so control and format
    /// characters are stripped and the length is capped.
    public static func cleanLabel(_ raw: String) -> String {
        let kept = raw.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
        }
        let trimmed = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces)
        let capped = String(trimmed.prefix(maxLabelLength))
        return capped.isEmpty ? "Untitled" : capped
    }
}

/// The contents of `accounts.json`. A file that lists the same id twice keeps the first.
public struct AccountList: Codable, Equatable, Sendable {
    public private(set) var accounts: [Account]

    public init(accounts: [Account] = []) {
        var seen = Set<UUID>()
        self.accounts = accounts.filter { seen.insert($0.id).inserted }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(accounts: try c.decodeIfPresent([Account].self, forKey: .accounts) ?? [])
    }

    public func account(_ id: UUID) -> Account? { accounts.first { $0.id == id } }

    public mutating func upsert(_ account: Account) {
        if let i = accounts.firstIndex(where: { $0.id == account.id }) {
            accounts[i] = account
        } else {
            accounts.append(account)
        }
    }

    public mutating func remove(_ id: UUID) { accounts.removeAll { $0.id == id } }
}

/// Where each account's private files live: `<root>/<account id>/…`, created 0700. `root` is
/// `accounts/` inside the app's Application Support folder (a temp folder in tests).
public struct AccountPaths: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root }

    public func directory(for account: UUID) -> URL {
        root.appendingPathComponent(account.uuidString, isDirectory: true)
    }

    /// The API key or Claude subscription token, as one line of text, mode 0600.
    public func secretFile(for account: UUID) -> URL {
        directory(for: account).appendingPathComponent("secret")
    }

    /// `CODEX_HOME` for this account's `codex login`; holds `auth.json` and `config.toml`.
    public func codexHome(for account: UUID) -> URL {
        directory(for: account).appendingPathComponent("codex", isDirectory: true)
    }

    /// `GEMINI_CLI_HOME` for this account; the CLI writes `.gemini/oauth_creds.json` inside it.
    public func geminiHome(for account: UUID) -> URL {
        directory(for: account).appendingPathComponent("gemini", isDirectory: true)
    }

    /// Creates the account's folder with owner-only permissions. Idempotent.
    public func prepare(_ account: UUID) throws {
        let fm = FileManager.default
        let attrs: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: attrs)
        try fm.createDirectory(at: directory(for: account), withIntermediateDirectories: true, attributes: attrs)
        try fm.setAttributes(attrs, ofItemAtPath: root.path)
        try fm.setAttributes(attrs, ofItemAtPath: directory(for: account).path)
    }

    /// Deletes everything stored for the account, including vendor CLI logins.
    public func remove(_ account: UUID) {
        try? FileManager.default.removeItem(at: directory(for: account))
    }
}

import Foundation

/// User settings, stored as hand-editable JSON:
/// `~/Library/Application Support/Manager/config.json`.
public struct AppConfig: Codable, Equatable, Sendable {
    /// Environment variables added to every terminal, across all workspaces and repos.
    public var env: [String: String] = [:]
    /// Lines of scrollback per terminal (memory bound).
    public var scrollbackLines: Int = 5_000
    /// Optional one-line Haiku summaries via the user's own `claude` CLI (off by default).
    public var haikuSummaries: Bool = false

    public init() {}

    // Tolerant decoding: missing keys keep their defaults, so old/handwritten files still load.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        env = try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
        scrollbackLines = try c.decodeIfPresent(Int.self, forKey: .scrollbackLines) ?? 5_000
        haikuSummaries = try c.decodeIfPresent(Bool.self, forKey: .haikuSummaries) ?? false
    }

    /// Clamp values that would hurt memory or make no sense.
    public var sanitized: AppConfig {
        var c = self
        c.scrollbackLines = min(max(scrollbackLines, 100), 100_000)
        c.env = env.filter { EnvBuilder.isValidKey($0.key) }
        return c
    }
}

/// Reads and writes JSON files under one directory, atomically.
public struct JSONStore: Sendable {
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    /// `~/Library/Application Support/Manager`.
    public static var appSupport: JSONStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return JSONStore(directory: base.appendingPathComponent("Manager", isDirectory: true))
    }

    public func url(_ name: String) -> URL { directory.appendingPathComponent(name) }

    public func load<T: Decodable>(_ type: T.Type, from name: String) -> T? {
        guard let data = try? Data(contentsOf: url(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    public func save<T: Encodable>(_ value: T, to name: String) throws {
        try FileManager.default.createDirectory(at: url(name).deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(value).write(to: url(name), options: .atomic)
    }

    public func modificationDate(_ name: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url(name).path))?[.modificationDate] as? Date
    }

    /// Load the config, creating a default file on first run so it's easy to find and edit.
    /// A file that exists but fails to parse is left untouched (never overwrite the user's edits).
    public func loadConfig() -> (config: AppConfig, error: String?) {
        let name = "config.json"
        guard FileManager.default.fileExists(atPath: url(name).path) else {
            let c = AppConfig()
            try? save(c, to: name)
            return (c, nil)
        }
        guard let data = try? Data(contentsOf: url(name)) else { return (AppConfig(), "config.json is unreadable") }
        do {
            return (try JSONDecoder().decode(AppConfig.self, from: data).sanitized, nil)
        } catch {
            return (AppConfig(), "config.json is invalid JSON; using defaults until it's fixed")
        }
    }
}

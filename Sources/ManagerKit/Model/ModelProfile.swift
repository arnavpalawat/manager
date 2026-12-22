import Foundation

/// A named set of Claude model settings applied when `claude` starts in a terminal.
///
/// The orchestrator is the main session model (`--model`, and switchable live with `/model`).
/// The subagent model and fallback chain can only be set at launch
/// (`CLAUDE_CODE_SUBAGENT_MODEL[_FORCE]`, `--fallback-model`), so they apply from the next launch.
public struct ModelProfile: Codable, Hashable, Identifiable, Sendable {
    /// The built-in "Default" profile: always present, editable, never deleted.
    public static let defaultID = UUID(uuidString: "00000000-0000-0000-0000-00000000DEF0")!
    /// Claude Code ignores fallback entries past three.
    public static let maxFallbacks = 3
    public static let maxNameLength = 40

    public var id: UUID
    public var name: String
    public var orchestrator: ModelChoice
    public var subagent: ModelChoice
    /// Also override subagents that set their own model (incl. built-in Explore/Plan).
    public var forceSubagent: Bool
    /// Fallback chain, in order. Invalid or extra entries are dropped at launch.
    public var fallback: [String]

    public init(id: UUID = UUID(), name: String, orchestrator: ModelChoice = .inherit,
                subagent: ModelChoice = .inherit, forceSubagent: Bool = false, fallback: [String] = []) {
        self.id = id
        self.name = name
        self.orchestrator = orchestrator
        self.subagent = subagent
        self.forceSubagent = forceSubagent
        self.fallback = fallback
    }

    public static let builtInDefault = ModelProfile(id: defaultID, name: "Default")

    /// Opt-in "Lean" preset: main model untouched, subagents on Sonnet, no force. Because force is off,
    /// built-in Explore/Plan keep following the main model; only general-purpose subagents move to Sonnet.
    /// Never part of a fresh or stored `ProfileSet`; see `ProfileSet.addPreset(_:)`.
    public static let leanID = UUID(uuidString: "00000000-0000-0000-0000-000000001EA0")!
    public static let builtInLean = ModelProfile(id: leanID, name: "Lean", orchestrator: .inherit,
                                                 subagent: .named("sonnet"), forceSubagent: false)

    public var isDefault: Bool { id == Self.defaultID }

    public var launchConfig: LaunchConfig {
        LaunchConfig(orchestrator: orchestrator, subagent: subagent, forceSubagent: forceSubagent, fallback: fallback)
    }

    /// See `LaunchConfig.subagentCostWarning`.
    public var subagentCostWarning: String? { launchConfig.subagentCostWarning }

    /// Single line, printable, length-capped; empty becomes "Untitled".
    public static func cleanName(_ s: String) -> String {
        let flat = s.unicodeScalars.filter { !$0.properties.generalCategory.isControlOrFormat }
        let t = String(String.UnicodeScalarView(flat)).trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "Untitled" : String(t.prefix(maxNameLength))
    }
}

private extension Unicode.GeneralCategory {
    var isControlOrFormat: Bool { self == .control || self == .format }
}

/// What a terminal's `claude` launches with. Serialised to the pane's launch file.
public struct LaunchConfig: Equatable, Sendable {
    public var orchestrator: ModelChoice
    public var subagent: ModelChoice
    public var forceSubagent: Bool
    public var fallback: [String]
    /// The account gateway URL for this pane (`ANTHROPIC_BASE_URL`), or nil to talk to Anthropic directly.
    /// Part of equality so a gateway change rewrites the launch file. Written only when
    /// `isValidBaseURL` accepts it, because the shell exports it into `claude`'s environment.
    public var baseURL: String?

    public init(orchestrator: ModelChoice = .inherit, subagent: ModelChoice = .inherit,
                forceSubagent: Bool = false, fallback: [String] = [], baseURL: String? = nil) {
        self.orchestrator = orchestrator
        self.subagent = subagent
        self.forceSubagent = forceSubagent
        self.fallback = fallback
        self.baseURL = baseURL
    }

    /// Valid, de-duplicated fallback names, capped at Claude Code's limit.
    public var cleanFallback: [String] {
        var seen = Set<String>()
        return Array(fallback.filter { ModelChoice.isValidName($0) && seen.insert($0).inserted }
            .prefix(ModelProfile.maxFallbacks))
    }

    /// Price tier of a model alias or full id (`opus`, `opus[1m]`, `claude-opus-4-5`); nil when unknown
    /// (e.g. `fable`, whose tier is not verified). Order: haiku < sonnet < opus.
    public enum Tier: Int, Comparable, Sendable {
        case haiku = 0, sonnet, opus
        public static func < (a: Tier, b: Tier) -> Bool { a.rawValue < b.rawValue }

        public init?(modelName: String) {
            var n = modelName.lowercased()
            if let i = n.firstIndex(of: "[") { n = String(n[..<i]) }
            if n.hasPrefix("claude-") { n = String(n.dropFirst(7)) }
            let family = n.prefix { $0 != "-" && $0 != "." && $0 != "_" }
            switch family {
            case "haiku": self = .haiku
            case "sonnet": self = .sonnet
            case "opus": self = .opus
            default: return nil
            }
        }
    }

    /// A short warning when force + the subagent model moves built-in Explore/Plan to a pricier tier than
    /// the main model alone would give them (Explore follows the main model, Plan inherits it; only force
    /// overrides their own settings). nil when there is nothing to warn about.
    ///
    /// Conservative: unknown tiers (fable, unrecognised ids) on either side never warn. A warning here
    /// never changes launch behaviour; it is text only.
    /// - Named main model: warn when the subagent tier is above the main model's tier.
    /// - `.inherit`: the account default is unknown to Manager, so warn only for Opus (nothing is pricier).
    public var subagentCostWarning: String? {
        guard forceSubagent, let sub = subagent.launchName, let subTier = Tier(modelName: sub) else { return nil }
        let pricier: Bool
        switch orchestrator {
        case .inherit:
            pricier = subTier == .opus
        case .named(let n):
            guard let parentTier = Tier(modelName: n) else { return nil }
            pricier = subTier > parentTier
        }
        guard pricier else { return nil }
        let name = "\(subTier)".capitalized
        return "Force runs built-in Explore/Plan on \(name), pricier than the main model would."
    }

    /// `key=value` lines read by the shell's `claude()` function. Only validated values are
    /// written; anything unset is omitted so Claude Code's own defaults apply.
    public var fileContents: String {
        var lines: [String] = []
        if let m = orchestrator.launchName { lines.append("model=" + m) }
        if let s = subagent.launchName {
            lines.append("subagent=" + s)
            if forceSubagent { lines.append("subagent_force=1") }
        }
        let fb = cleanFallback
        if !fb.isEmpty { lines.append("fallback=" + fb.joined(separator: ",")) }
        if let u = baseURL, Self.isValidBaseURL(u) { lines.append("base_url=" + u) }
        return lines.map { $0 + "\n" }.joined()
    }

    // MARK: Gateway base URL

    /// Accepts exactly Manager's own gateway shape, `http://127.0.0.1:<port>/p/<PANE-UUID>/<secret>`, and
    /// nothing else: the value reaches a shell and then a socket, so any other host, scheme, userinfo,
    /// query, fragment, extra segment or trailing slash is refused rather than normalised. The port has no
    /// leading zero, the UUID is uppercase (as `UUID.uuidString` prints it), and the secret is 20 to 64
    /// URL-safe characters. The zsh `claude()` function re-checks the same shape with its own regex.
    public static func isValidBaseURL(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        let prefix = Array("http://127.0.0.1:".utf8)
        guard bytes.starts(with: prefix) else { return false }
        let parts = bytes[prefix.count...].split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        guard parts.count == 4, parts[1].elementsEqual("p".utf8) else { return false }
        return isValidPort(parts[0]) && isUppercaseUUID(parts[2]) && isValidSecret(parts[3])
    }

    private static func isValidPort(_ b: ArraySlice<UInt8>) -> Bool {
        guard (1...5).contains(b.count), b.first != UInt8(ascii: "0"), b.allSatisfy({ isIn($0, "0", "9") }),
              let n = Int(String(decoding: b, as: UTF8.self)) else { return false }
        return n <= 65535
    }

    private static func isUppercaseUUID(_ b: ArraySlice<UInt8>) -> Bool {
        let dashes: Set = [8, 13, 18, 23]
        guard b.count == 36 else { return false }
        return b.enumerated().allSatisfy { i, c in
            dashes.contains(i) ? c == UInt8(ascii: "-") : isIn(c, "0", "9") || isIn(c, "A", "F")
        }
    }

    private static func isValidSecret(_ b: ArraySlice<UInt8>) -> Bool {
        (20...64).contains(b.count) && b.allSatisfy { c in
            isIn(c, "0", "9") || isIn(c, "A", "Z") || isIn(c, "a", "z")
                || c == UInt8(ascii: "_") || c == UInt8(ascii: "-")
        }
    }

    /// Byte comparison, so no Unicode normalisation or locale can widen what is accepted.
    private static func isIn(_ c: UInt8, _ lo: Unicode.Scalar, _ hi: Unicode.Scalar) -> Bool {
        c >= UInt8(ascii: lo) && c <= UInt8(ascii: hi)
    }
}

/// What a dropdown has selected: a profile, or a plain model (orchestrator only).
public enum ModelSelection: Hashable, Sendable {
    case profile(UUID)
    case model(String)

    public static let `default` = ModelSelection.profile(ModelProfile.defaultID)

    public var storedValue: String {
        switch self {
        case .profile(let id): return "profile:" + id.uuidString
        case .model(let n): return "model:" + n
        }
    }

    public init?(storedValue s: String) {
        if s.hasPrefix("profile:"), let id = UUID(uuidString: String(s.dropFirst(8))) {
            self = .profile(id)
        } else if s.hasPrefix("model:"), ModelChoice.isValidName(String(s.dropFirst(6))) {
            self = .model(String(s.dropFirst(6)))
        } else {
            return nil
        }
    }
}

/// The user's profiles. "Default" is always first and can't be removed.
public struct ProfileSet: Codable, Equatable, Sendable {
    public private(set) var profiles: [ModelProfile]

    /// Plain models offered next to profiles.
    public static let models: [String] = ModelChoice.catalog.compactMap(\.launchName)

    public init(profiles: [ModelProfile] = []) {
        var list = profiles.filter { !$0.isDefault }
        list.insert(profiles.first(where: \.isDefault) ?? .builtInDefault, at: 0)
        self.profiles = list
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(profiles: try c.decode([ModelProfile].self, forKey: .profiles))
    }

    public func profile(_ id: UUID) -> ModelProfile? { profiles.first { $0.id == id } }

    /// Insert or replace by id; names are cleaned.
    public mutating func upsert(_ p: ModelProfile) {
        var p = p
        p.name = p.isDefault ? "Default" : ModelProfile.cleanName(p.name)
        if let i = profiles.firstIndex(where: { $0.id == p.id }) { profiles[i] = p } else { profiles.append(p) }
    }

    /// Opt-in profiles offered by the editor. Not added automatically: existing and fresh sets are unchanged.
    public static let presets: [ModelProfile] = [.builtInLean]

    /// Adds a preset unless one with its id exists (so it can't duplicate). Returns the id to select.
    /// A preset the user deleted can be added again; edits to an existing one are left alone.
    @discardableResult
    public mutating func addPreset(_ preset: ModelProfile) -> UUID {
        if profile(preset.id) == nil { upsert(preset) }
        return preset.id
    }

    /// Removes a profile; "Default" is never removed.
    public mutating func remove(_ id: UUID) {
        guard id != ModelProfile.defaultID else { return }
        profiles.removeAll { $0.id == id }
    }

    /// A deleted profile falls back to Default.
    public func resolve(_ s: ModelSelection) -> LaunchConfig {
        switch s {
        case .profile(let id): return (profile(id) ?? profiles[0]).launchConfig
        case .model(let n): return LaunchConfig(orchestrator: .named(n))
        }
    }

    /// The selection itself if it still exists, else Default.
    public func validated(_ s: ModelSelection) -> ModelSelection {
        if case .profile(let id) = s, profile(id) == nil { return .default }
        return s
    }

    public func displayName(_ s: ModelSelection) -> String {
        switch validated(s) {
        case .profile(let id): return profile(id)?.name ?? "Default"
        case .model(let n): return ModelChoice.named(n).displayName
        }
    }
}

extension ModelChoice: Codable {
    public init(from decoder: Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        self = ModelChoice(storedValue: s) ?? .inherit
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(storedValue)
    }
}

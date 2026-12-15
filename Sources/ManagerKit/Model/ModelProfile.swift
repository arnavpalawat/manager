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

    public var isDefault: Bool { id == Self.defaultID }

    public var launchConfig: LaunchConfig {
        LaunchConfig(orchestrator: orchestrator, subagent: subagent, forceSubagent: forceSubagent, fallback: fallback)
    }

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

    public init(orchestrator: ModelChoice = .inherit, subagent: ModelChoice = .inherit,
                forceSubagent: Bool = false, fallback: [String] = []) {
        self.orchestrator = orchestrator
        self.subagent = subagent
        self.forceSubagent = forceSubagent
        self.fallback = fallback
    }

    /// Valid, de-duplicated fallback names, capped at Claude Code's limit.
    public var cleanFallback: [String] {
        var seen = Set<String>()
        return Array(fallback.filter { ModelChoice.isValidName($0) && seen.insert($0).inserted }
            .prefix(ModelProfile.maxFallbacks))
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
        return lines.map { $0 + "\n" }.joined()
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

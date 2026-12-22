import Foundation

/// Which model a route target asks its account for.
public enum TargetModel: Hashable, Sendable {
    /// Keep whatever model Claude Code asked for. Only meaningful for Claude accounts, where it
    /// lets subagent and background (haiku) calls keep their own model.
    case asRequested
    /// Always use this vendor model id.
    case named(String)

    public static let maxNameLength = 100

    /// Model ids go into upstream URLs and JSON bodies, so only a conservative character set
    /// is accepted.
    public static func isValidName(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= maxNameLength else { return false }
        return s.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-:".unicodeScalars.contains($0))
        }
    }

    public var name: String? {
        if case .named(let n) = self { return n }
        return nil
    }
}

extension TargetModel: Codable {
    /// Stored as a single string; the empty string means "as requested". An invalid name
    /// decodes as "as requested" so one bad entry cannot poison the whole file.
    public init(from decoder: Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        self = TargetModel.isValidName(s) ? .named(s) : .asRequested
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(name ?? "")
    }
}

/// One step of a route: an account and the model to use on it.
public struct RouteTarget: Codable, Hashable, Sendable {
    public var accountID: UUID
    public var model: TargetModel
    /// For non-Claude targets, the model that serves Claude Code's haiku-tier background
    /// requests (titles, summaries). Nil uses `model` for those too.
    public var smallModel: String?

    public init(accountID: UUID, model: TargetModel = .asRequested, smallModel: String? = nil) {
        self.accountID = accountID
        self.model = model
        self.smallModel = smallModel.flatMap { TargetModel.isValidName($0) ? $0 : nil }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(accountID: try c.decode(UUID.self, forKey: .accountID),
                  model: try c.decodeIfPresent(TargetModel.self, forKey: .model) ?? .asRequested,
                  smallModel: try c.decodeIfPresent(String.self, forKey: .smallModel))
    }
}

/// An ordered failover chain. The gateway tries targets first to last, skipping accounts that
/// are disabled, missing, or cooling down after a limit.
public struct Route: Codable, Hashable, Identifiable, Sendable {
    public static let maxNameLength = 40
    public static let maxTargets = 16

    public var id: UUID
    public var name: String
    public var chain: [RouteTarget]

    public init(id: UUID = UUID(), name: String, chain: [RouteTarget] = []) {
        self.id = id
        self.name = Account.cleanLabel(name)
        self.chain = Array(chain.prefix(Route.maxTargets))
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(UUID.self, forKey: .id),
                  name: try c.decodeIfPresent(String.self, forKey: .name) ?? "",
                  chain: try c.decodeIfPresent([RouteTarget].self, forKey: .chain) ?? [])
    }
}

/// What a pane (or the app default) is pointed at.
public enum RouteSelection: Hashable, Sendable {
    /// No gateway: `claude` talks to Anthropic directly with the machine's own login, exactly
    /// as it did before accounts existed.
    case direct
    case route(UUID)

    public var storedValue: String {
        switch self {
        case .direct: return "direct"
        case .route(let id): return "route:" + id.uuidString
        }
    }

    public init?(storedValue: String) {
        if storedValue == "direct" {
            self = .direct
        } else if storedValue.hasPrefix("route:"), let id = UUID(uuidString: String(storedValue.dropFirst(6))) {
            self = .route(id)
        } else {
            return nil
        }
    }
}

extension RouteSelection: Codable {
    public init(from decoder: Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        self = RouteSelection(storedValue: s) ?? .direct
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(storedValue)
    }
}

/// The contents of `routing.json`: every route and the app-wide default.
public struct RoutingConfig: Codable, Equatable, Sendable {
    public private(set) var routes: [Route]
    public private(set) var defaultSelection: RouteSelection

    public init(routes: [Route] = [], defaultSelection: RouteSelection = .direct) {
        var seen = Set<UUID>()
        self.routes = routes.filter { seen.insert($0.id).inserted }
        self.defaultSelection = .direct
        self.defaultSelection = validated(defaultSelection)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(routes: try c.decodeIfPresent([Route].self, forKey: .routes) ?? [],
                  defaultSelection: try c.decodeIfPresent(RouteSelection.self, forKey: .defaultSelection) ?? .direct)
    }

    public func route(_ id: UUID) -> Route? { routes.first { $0.id == id } }

    /// A selection naming a deleted route falls back to Direct.
    public func validated(_ s: RouteSelection) -> RouteSelection {
        if case .route(let id) = s, route(id) == nil { return .direct }
        return s
    }

    /// The route a selection resolves to; nil means Direct.
    public func resolve(_ s: RouteSelection) -> Route? {
        if case .route(let id) = validated(s) { return route(id) }
        return nil
    }

    public func displayName(_ s: RouteSelection) -> String {
        resolve(s)?.name ?? "Direct"
    }

    public mutating func upsert(_ route: Route) {
        if let i = routes.firstIndex(where: { $0.id == route.id }) {
            routes[i] = route
        } else {
            routes.append(route)
        }
    }

    public mutating func remove(_ id: UUID) {
        routes.removeAll { $0.id == id }
        defaultSelection = validated(defaultSelection)
    }

    public mutating func setDefault(_ s: RouteSelection) { defaultSelection = validated(s) }

    /// Drops chain entries whose account no longer exists.
    public mutating func prune(keeping accounts: Set<UUID>) {
        for i in routes.indices {
            routes[i].chain.removeAll { !accounts.contains($0.accountID) }
        }
    }
}

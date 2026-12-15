import Foundation

/// The parts of Claude Code's status-line JSON (stdin of a `statusLine` command) that the
/// usage display needs. Documented at code.claude.com/docs/en/statusline.
public struct StatusSnapshot: Decodable, Equatable, Sendable {
    public struct Window: Decodable, Equatable, Sendable {
        /// 0–100.
        public var usedPercentage: Double
        /// Unix seconds.
        public var resetsAt: Double
        enum CodingKeys: String, CodingKey { case usedPercentage = "used_percentage", resetsAt = "resets_at" }
    }

    public struct RateLimits: Decodable, Equatable, Sendable {
        public var fiveHour: Window?
        public var sevenDay: Window?
        enum CodingKeys: String, CodingKey { case fiveHour = "five_hour", sevenDay = "seven_day" }
    }

    public var sessionId: String
    /// Session-cumulative list-price estimate; restarts with a new session.
    public var costUSD: Double
    /// Session-cumulative input + output tokens.
    public var tokens: Int
    /// Only for Pro/Max/Ultra subscribers, after the first response.
    public var rateLimits: RateLimits?

    enum CodingKeys: String, CodingKey { case sessionId = "session_id", cost, contextWindow = "context_window", rateLimits = "rate_limits" }
    enum CostKeys: String, CodingKey { case total = "total_cost_usd" }
    enum ContextKeys: String, CodingKey { case input = "total_input_tokens", output = "total_output_tokens" }

    public init(sessionId: String, costUSD: Double, tokens: Int, rateLimits: RateLimits? = nil) {
        self.sessionId = sessionId
        self.costUSD = costUSD
        self.tokens = tokens
        self.rateLimits = rateLimits
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        let cost = try? c.nestedContainer(keyedBy: CostKeys.self, forKey: .cost)
        costUSD = max(0, (try? cost?.decode(Double.self, forKey: .total)) ?? 0)
        let ctx = try? c.nestedContainer(keyedBy: ContextKeys.self, forKey: .contextWindow)
        let input = (try? ctx?.decode(Int.self, forKey: .input)) ?? 0
        let output = (try? ctx?.decode(Int.self, forKey: .output)) ?? 0
        tokens = max(0, input) + max(0, output)
        rateLimits = try? c.decodeIfPresent(RateLimits.self, forKey: .rateLimits)
    }

    public static func parse(_ data: Data) -> StatusSnapshot? {
        try? JSONDecoder().decode(StatusSnapshot.self, from: data)
    }
}

/// Today's spend across Claude sessions started in Manager, plus the latest plan limits.
///
/// Status snapshots carry session-cumulative totals, so each new snapshot adds only its
/// increase over the last one seen for that session. A drop means the counter restarted
/// (e.g. `/clear`), and the new value counts in full. Totals restart at local midnight.
public struct UsageLedger: Codable, Equatable, Sendable {
    public struct Limit: Codable, Equatable, Sendable {
        public var usedPercentage: Double
        public var resetsAt: Double
    }

    struct Seen: Codable, Equatable, Sendable {
        var cost: Double
        var tokens: Int
        var at: Double
    }

    public private(set) var day: String = ""
    public private(set) var costUSD: Double = 0
    public private(set) var tokens: Int = 0
    public private(set) var fiveHour: Limit?
    public private(set) var sevenDay: Limit?
    var sessions: [String: Seen] = [:]

    /// Sessions not heard from for this long are forgotten.
    static let sessionTTL: Double = 2 * 86_400

    public init() {}

    public static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    public mutating func record(_ s: StatusSnapshot, now: Date, calendar: Calendar = .current) {
        rollOver(now: now, calendar: calendar)
        let t = now.timeIntervalSince1970
        let prev = sessions[s.sessionId]
        let dCost = prev.map { s.costUSD >= $0.cost ? s.costUSD - $0.cost : s.costUSD } ?? s.costUSD
        let dTokens = prev.map { s.tokens >= $0.tokens ? s.tokens - $0.tokens : s.tokens } ?? s.tokens
        costUSD += dCost
        tokens += dTokens
        sessions[s.sessionId] = Seen(cost: s.costUSD, tokens: s.tokens, at: t)
        sessions = sessions.filter { t - $0.value.at < Self.sessionTTL }

        // Plan limits are account-wide: the newest report wins, per window.
        if let w = s.rateLimits?.fiveHour { fiveHour = Limit(usedPercentage: w.usedPercentage, resetsAt: w.resetsAt) }
        if let w = s.rateLimits?.sevenDay { sevenDay = Limit(usedPercentage: w.usedPercentage, resetsAt: w.resetsAt) }
    }

    /// Start a new day's totals if the date changed (sessions are kept so only new spend counts).
    public mutating func rollOver(now: Date, calendar: Calendar = .current) {
        let key = Self.dayKey(now, calendar: calendar)
        guard key != day else { return }
        day = key
        costUSD = 0
        tokens = 0
    }

    /// A window whose reset time has passed no longer describes current usage.
    public func liveLimits(now: Date) -> (fiveHour: Limit?, sevenDay: Limit?) {
        let t = now.timeIntervalSince1970
        return (fiveHour.flatMap { $0.resetsAt > t ? $0 : nil }, sevenDay.flatMap { $0.resetsAt > t ? $0 : nil })
    }

    /// "5h 54% · 7d 28%", or nil when no live window is known.
    public func limitsText(now: Date) -> String? {
        let (h5, d7) = liveLimits(now: now)
        let parts = [h5.map { "5h \(Int($0.usedPercentage.rounded()))%" },
                     d7.map { "7d \(Int($0.usedPercentage.rounded()))%" }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// "5h 54% · 7d 28% · today $4.12 · 1.2M tok" (today's part only if on the current day).
    public func summary(now: Date, calendar: Calendar = .current) -> String {
        var parts: [String] = []
        if let l = limitsText(now: now) { parts.append(l) }
        let today = day == Self.dayKey(now, calendar: calendar)
        parts.append("today " + Self.formatCost(today ? costUSD : 0) + " · " + Self.formatTokens(today ? tokens : 0) + " tok")
        return parts.joined(separator: " · ")
    }

    public static func formatCost(_ usd: Double) -> String { String(format: "$%.2f", usd) }

    public static func formatTokens(_ n: Int) -> String {
        switch n {
        case ..<1_000: return "\(n)"
        case ..<1_000_000: return String(format: "%.1fK", Double(n) / 1_000)
        default: return String(format: "%.1fM", Double(n) / 1_000_000)
        }
    }
}

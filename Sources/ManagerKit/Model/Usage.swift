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

    /// Token counts of one API request (`context_window.current_usage`).
    public struct Usage: Codable, Equatable, Sendable {
        public var input = 0, output = 0, cacheCreation = 0, cacheRead = 0
        enum CodingKeys: String, CodingKey {
            case input = "input_tokens", output = "output_tokens"
            case cacheCreation = "cache_creation_input_tokens", cacheRead = "cache_read_input_tokens"
        }

        /// Per-component ceiling (about 1e12 tokens, far beyond any real request).
        static let maxComponent = 1 << 40

        public init(input: Int = 0, output: Int = 0, cacheCreation: Int = 0, cacheRead: Int = 0) {
            // Clamped so sums and per-request multiples of garbage values can never overflow.
            func clamp(_ v: Int) -> Int { min(max(0, v), Self.maxComponent) }
            self.input = clamp(input); self.output = clamp(output)
            self.cacheCreation = clamp(cacheCreation); self.cacheRead = clamp(cacheRead)
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func n(_ k: CodingKeys) -> Int { max(0, (try? c.decodeIfPresent(Int.self, forKey: k)) ?? 0) }
            self.init(input: n(.input), output: n(.output), cacheCreation: n(.cacheCreation), cacheRead: n(.cacheRead))
        }

        /// The request's whole prompt: fresh + cache-written + cache-read input.
        public var promptTokens: Int { input + cacheCreation + cacheRead }
        /// Everything the request processed (prompt + output).
        public var processed: Int { promptTokens + output }
    }

    /// `prompt_cache` (Claude Code 2.1.251+).
    public struct PromptCache: Decodable, Equatable, Sendable {
        /// Session-cumulative cache_read / (input + cache_creation + cache_read), 0–1.
        public var hitRatio: Double?
        /// Session-cumulative API request count.
        public var requests: Int?
        public var warm: Bool?
        /// Unix seconds.
        public var expiresAt: Double?
        public var ttl: String?
        enum CodingKeys: String, CodingKey { case hitRatio = "hit_ratio", requests, warm, expiresAt = "expires_at", ttl }

        public init(hitRatio: Double? = nil, requests: Int? = nil, warm: Bool? = nil, expiresAt: Double? = nil, ttl: String? = nil) {
            self.hitRatio = hitRatio; self.requests = requests; self.warm = warm; self.expiresAt = expiresAt; self.ttl = ttl
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hitRatio = (try? c.decodeIfPresent(Double.self, forKey: .hitRatio)).flatMap { $0 >= 0 ? min($0, 1) : nil }
            requests = (try? c.decodeIfPresent(Int.self, forKey: .requests)).flatMap { $0 >= 0 ? $0 : nil }
            warm = try? c.decodeIfPresent(Bool.self, forKey: .warm)
            expiresAt = try? c.decodeIfPresent(Double.self, forKey: .expiresAt)
            ttl = try? c.decodeIfPresent(String.self, forKey: .ttl)
        }
    }

    public var sessionId: String
    /// Session-cumulative list-price estimate; restarts with a new session.
    public var costUSD: Double
    /// `total_input_tokens + total_output_tokens`: the size of the MOST RECENT response's context,
    /// not a running total. Never add these up across snapshots.
    public var contextTokens: Int
    /// The last API request's token counts; nil before the first response and after `/compact`.
    public var currentUsage: Usage?
    /// `current_usage` was present and explicitly null (before the first response, or after
    /// `/compact`), as opposed to absent (older Claude Code).
    public var currentUsageIsNull = false
    public var contextWindowSize: Int?
    /// `context_window.used_percentage` (0–100); null right after `/compact`.
    public var usedPercentage: Double?
    public var promptCache: PromptCache?
    /// Only for Pro/Max/Ultra subscribers, after the first response.
    public var rateLimits: RateLimits?

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id", cost, contextWindow = "context_window", promptCache = "prompt_cache", rateLimits = "rate_limits"
    }
    enum CostKeys: String, CodingKey { case total = "total_cost_usd" }
    enum ContextKeys: String, CodingKey {
        case input = "total_input_tokens", output = "total_output_tokens", size = "context_window_size"
        case used = "used_percentage", current = "current_usage"
    }

    public init(sessionId: String, costUSD: Double, contextTokens: Int, currentUsage: Usage? = nil,
                contextWindowSize: Int? = nil, usedPercentage: Double? = nil,
                promptCache: PromptCache? = nil, rateLimits: RateLimits? = nil) {
        self.sessionId = sessionId
        self.costUSD = costUSD
        self.contextTokens = contextTokens
        self.currentUsage = currentUsage
        self.contextWindowSize = contextWindowSize
        self.usedPercentage = usedPercentage
        self.promptCache = promptCache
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
        contextTokens = min(max(0, input), Usage.maxComponent) + min(max(0, output), Usage.maxComponent)
        currentUsage = (try? ctx?.decodeIfPresent(Usage.self, forKey: .current)) ?? nil
        currentUsageIsNull = (try? ctx?.decodeNil(forKey: .current)) ?? false
        contextWindowSize = ((try? ctx?.decodeIfPresent(Int.self, forKey: .size)) ?? nil).flatMap { $0 > 0 ? $0 : nil }
        usedPercentage = ((try? ctx?.decodeIfPresent(Double.self, forKey: .used)) ?? nil).flatMap { $0 >= 0 ? $0 : nil }
        promptCache = (try? c.decodeIfPresent(PromptCache.self, forKey: .promptCache)) ?? nil
        rateLimits = try? c.decodeIfPresent(RateLimits.self, forKey: .rateLimits)
    }

    /// The most recent API request, if one is known. Payloads without `current_usage` (older Claude
    /// Code) still describe the last response through `total_input_tokens` + `total_output_tokens`.
    /// nil before the first response and after `/compact` (explicit null `current_usage`, or all-zero counts).
    public var lastCall: Usage? {
        if currentUsage == nil && currentUsageIsNull { return nil }
        let u = currentUsage ?? Usage(input: contextTokens, output: 0)
        return u.processed > 0 ? u : nil
    }

    /// How full the context is, 0–100: the last request's prompt over the window size, else
    /// Claude's own `used_percentage`. nil when neither is known (e.g. right after `/compact`).
    public var contextFillPercent: Double? {
        if let u = currentUsage, u.promptTokens > 0, let size = contextWindowSize {
            return min(100, Double(u.promptTokens) / Double(size) * 100)
        }
        return usedPercentage.map { min(100, $0) }
    }

    /// Share of the last request's prompt served from cache, 0–100: the session-cumulative
    /// `prompt_cache.hit_ratio` when reported, else the last request's own read share.
    public var cacheHitPercent: Double? {
        if let r = promptCache?.hitRatio { return r * 100 }
        if let u = currentUsage, u.promptTokens > 0 { return Double(u.cacheRead) / Double(u.promptTokens) * 100 }
        return nil
    }

    /// "ctx 62% · cache 91%" for one pane's status line; either part is left out when unknown, and
    /// nil when both are. Numbers only, so nothing from the payload's strings can reach a terminal.
    public var paneText: String? {
        let parts = [contextFillPercent.map { "ctx \(Int($0.rounded()))%" },
                     cacheHitPercent.map { "cache \(Int($0.rounded()))%" }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    public static func parse(_ data: Data) -> StatusSnapshot? {
        try? JSONDecoder().decode(StatusSnapshot.self, from: data)
    }
}

/// Today's spend across Claude sessions started in Manager, plus the latest plan limits.
///
/// Cost is session-cumulative, so each snapshot adds only its increase over the last one seen
/// for that session (a drop means the counter restarted, e.g. a new session, and counts in full).
///
/// Tokens are counted per API request, because the status line reports only the LAST request's
/// numbers (`current_usage`), never a running total. How many requests a snapshot reveals:
/// - `prompt_cache.requests` (session-cumulative) present: its increase since the last snapshot.
///   Unchanged means a repeat of the same request (no tokens); a drop means the counter restarted
///   and the new value counts in full.
/// - Otherwise: one request if `current_usage` differs from the last snapshot's, none if identical.
///   (Two back-to-back requests with identical usage, or snapshots skipped without a counter, go
///   uncounted: the fallback can only undercount.)
/// - A session first seen mid-way (no ledger entry) counts one request, whatever its counter says:
///   how many of those requests are today's, or were ever seen, is unknown. A counter restart
///   counts the new value in full (it is small by construction), capped per snapshot.
/// - No `current_usage` (before the first response, or `/compact`) adds nothing and clears the
///   remembered usage, so the next response always counts. The counter baseline still advances, so
///   the summarising request itself is never counted: a small, known undercount.
///
/// When the counter jumps by more than 1 (the status line refreshed less often than requests
/// happened), only the newest request's usage is known. The skipped requests are ESTIMATED by
/// interpolating linearly, per component, from the previous snapshot's usage to this one (a
/// session's context grows roughly steadily); with no previous usage (after a counter restart) they are assumed equal to
/// the newest. Their tokens are tallied in `estimatedTokens`. Totals restart at local midnight.
public struct UsageLedger: Codable, Equatable, Sendable {
    public struct Limit: Codable, Equatable, Sendable {
        public var usedPercentage: Double
        public var resetsAt: Double
    }

    struct Seen: Codable, Equatable, Sendable {
        var cost: Double
        var at: Double
        /// `prompt_cache.requests` at the last snapshot; nil from older saved state or old Claude Code.
        var requests: Int?
        /// Usage of the last counted request; nil right after `/compact` or from older saved state.
        var last: StatusSnapshot.Usage?
    }

    public private(set) var day: String = ""
    public private(set) var costUSD: Double = 0
    /// Tokens processed by API requests today (input + cache writes + cache reads + output).
    public private(set) var tokens: Int = 0
    /// The part of `tokens` that was inferred for requests no snapshot showed (see the type docs).
    public private(set) var estimatedTokens: Int = 0
    /// Today's prompt tokens and how many of them were cache reads.
    public private(set) var promptTokens: Int = 0
    public private(set) var cacheReadTokens: Int = 0
    public private(set) var fiveHour: Limit?
    public private(set) var sevenDay: Limit?
    var sessions: [String: Seen] = [:]

    /// Sessions not heard from for this long are forgotten.
    static let sessionTTL: Double = 2 * 86_400
    /// Upper bound on requests credited to one snapshot, so a garbage counter jump cannot flood the totals.
    static let maxRequestsPerSnapshot = 1_000

    public init() {}

    // Ledgers saved before per-request counting lack the newer keys.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        day = try c.decodeIfPresent(String.self, forKey: .day) ?? ""
        costUSD = try c.decodeIfPresent(Double.self, forKey: .costUSD) ?? 0
        tokens = try c.decodeIfPresent(Int.self, forKey: .tokens) ?? 0
        estimatedTokens = try c.decodeIfPresent(Int.self, forKey: .estimatedTokens) ?? 0
        promptTokens = try c.decodeIfPresent(Int.self, forKey: .promptTokens) ?? 0
        cacheReadTokens = try c.decodeIfPresent(Int.self, forKey: .cacheReadTokens) ?? 0
        fiveHour = try c.decodeIfPresent(Limit.self, forKey: .fiveHour)
        sevenDay = try c.decodeIfPresent(Limit.self, forKey: .sevenDay)
        sessions = try c.decodeIfPresent([String: Seen].self, forKey: .sessions) ?? [:]
    }

    public static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Today's share of prompt tokens served from cache, 0–1; nil before any request today.
    public var cacheHitRatio: Double? {
        promptTokens > 0 ? Double(cacheReadTokens) / Double(promptTokens) : nil
    }

    public mutating func record(_ s: StatusSnapshot, now: Date, calendar: Calendar = .current) {
        rollOver(now: now, calendar: calendar)
        let t = now.timeIntervalSince1970
        let prev = sessions[s.sessionId]
        let dCost = prev.map { s.costUSD >= $0.cost ? s.costUSD - $0.cost : s.costUSD } ?? s.costUSD
        costUSD += dCost

        let call = s.lastCall
        if let call {
            let (count, base) = newRequests(s, call: call, prev: prev)
            if count > 0 { add(call, count: min(count, Self.maxRequestsPerSnapshot), since: base) }
        }
        sessions[s.sessionId] = Seen(cost: s.costUSD, at: t, requests: s.promptCache?.requests, last: call)
        sessions = sessions.filter { t - $0.value.at < Self.sessionTTL }

        // Plan limits are account-wide: the newest report wins, per window.
        if let w = s.rateLimits?.fiveHour { fiveHour = Limit(usedPercentage: w.usedPercentage, resetsAt: w.resetsAt) }
        if let w = s.rateLimits?.sevenDay { sevenDay = Limit(usedPercentage: w.usedPercentage, resetsAt: w.resetsAt) }
    }

    /// How many requests this snapshot reveals beyond the last one, and the previous request's
    /// usage to interpolate from (nil = unknown).
    private func newRequests(_ s: StatusSnapshot, call: StatusSnapshot.Usage, prev: Seen?) -> (Int, StatusSnapshot.Usage?) {
        guard let r = s.promptCache?.requests else { return (call != prev?.last ? 1 : 0, nil) }
        guard let prev else { return (1, nil) }  // r - ? is unknown: only the request in hand is certain
        guard let pr = prev.requests else { return (call != prev.last ? 1 : 0, nil) }  // no counter baseline yet
        if r == pr { return (0, nil) }
        if r < pr { return (max(1, r), nil) }                                           // counter restarted
        return (r - pr, prev.last)
    }

    private static func sat(_ a: Int, _ b: Int) -> Int { a.addingReportingOverflow(b).overflow ? Int.max : a + b }

    private mutating func add(_ call: StatusSnapshot.Usage, count n: Int, since base: StatusSnapshot.Usage?) {
        var total = call
        if n > 1 {
            if let base {
                // Sum of n linearly interpolated requests ending at `call`: n*b + (c - b)*(n + 1)/2.
                func part(_ c: Int, _ b: Int) -> Int { max(0, Int((Double(n * b) + Double(c - b) * Double(n + 1) / 2).rounded())) }
                total = StatusSnapshot.Usage(input: part(call.input, base.input), output: part(call.output, base.output),
                                             cacheCreation: part(call.cacheCreation, base.cacheCreation),
                                             cacheRead: part(call.cacheRead, base.cacheRead))
            } else {
                total = StatusSnapshot.Usage(input: call.input * n, output: call.output * n,
                                             cacheCreation: call.cacheCreation * n, cacheRead: call.cacheRead * n)
            }
            estimatedTokens = Self.sat(estimatedTokens, max(0, total.processed - call.processed))
        }
        tokens = Self.sat(tokens, total.processed)
        promptTokens = Self.sat(promptTokens, total.promptTokens)
        cacheReadTokens = Self.sat(cacheReadTokens, total.cacheRead)
    }

    /// Start a new day's totals if the date changed (sessions are kept so only new spend counts).
    public mutating func rollOver(now: Date, calendar: Calendar = .current) {
        let key = Self.dayKey(now, calendar: calendar)
        guard key != day else { return }
        day = key
        costUSD = 0
        tokens = 0
        estimatedTokens = 0
        promptTokens = 0
        cacheReadTokens = 0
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

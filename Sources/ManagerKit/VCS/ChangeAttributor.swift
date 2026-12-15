import Foundation

/// What a terminal was doing, as sampled by the app. All paths must be canonical
/// (symlinks resolved) so they compare with FSEvents paths and the repo root.
public struct TerminalActivity: Equatable, Sendable {
    public var paneID: PaneID
    /// Completed foreground-command windows, oldest first.
    public var busyWindows: [ClosedRange<Date>]
    /// Start of the command running right now, if any.
    public var openBusySince: Date?
    /// Shell cwd and foreground-process cwd (either may place the terminal in the repo).
    public var cwds: [String]

    public init(paneID: PaneID, busyWindows: [ClosedRange<Date>] = [],
                openBusySince: Date? = nil, cwds: [String] = []) {
        self.paneID = paneID; self.busyWindows = busyWindows
        self.openBusySince = openBusySince; self.cwds = cwds
    }
}

public enum Attribution: Hashable, Sendable {
    /// Exactly one terminal was busy in the repo.
    case terminal(PaneID)
    /// Several were; any of them may have written it.
    case ambiguous(Set<PaneID>)
    /// None were (another app, or a command too fast to observe).
    case external
}

public struct ChangeEvent: Equatable, Sendable {
    public var time: Date
    public var path: String
    public var kind: PathChange.Kind
    public var attribution: Attribution
}

public struct FileRecord: Equatable, Sendable {
    public var change: PathChange
    /// Terminals definitely responsible for at least one write.
    public var owners: Set<PaneID> = []
    /// Candidates from ambiguous writes.
    public var suspects: Set<PaneID> = []
    public var external = false
    public var lastSeen: Date
}

public struct ChangeGroup: Equatable, Sendable {
    public enum Key: Hashable, Sendable {
        case terminal(PaneID), ambiguous, external, unobserved
    }
    public var key: Key
    public var files: [FileRecord]
}

/// Infers which terminal caused each working-tree change. Pure state machine:
/// the caller supplies time, file events, terminal activity and `git status`.
///
/// Flow: `observe` queues attributions for changed paths; `reconcile` applies those
/// observed before the status run started, then syncs records with the status
/// (clean files drop out). Observations newer than the cutoff wait for the next run.
public struct ChangeAttributor: Sendable {
    public let repoRoot: String
    /// Slack around busy windows: PTY output (our sampling trigger) lags file writes.
    public var grace: TimeInterval = 1.0
    public var timelineCap = 1000

    public private(set) var records: [String: FileRecord] = [:]
    /// Dirty files no observed write explains: dirty when tracking began, or changed while
    /// events were missed. Never credited unless a later write is observed.
    public private(set) var baseline: [String: PathChange] = [:]
    /// Newest last.
    public private(set) var timeline: [ChangeEvent] = []

    private var pending: [(time: Date, path: String, attribution: Attribution)] = []

    public init(repoRoot: String, baseline: [PathChange]) {
        self.repoRoot = repoRoot.hasSuffix("/") ? String(repoRoot.dropLast()) : repoRoot
        for c in baseline { self.baseline[c.path] = c }
    }

    // MARK: Input

    /// Record that absolute `paths` changed at `time`. Paths outside the repo or in `.git/` are ignored.
    public mutating func observe(paths: [String], at time: Date, activity: [TerminalActivity]) {
        let rel = paths.compactMap(relativePath)
        guard !rel.isEmpty else { return }
        let attribution = attribute(at: time, activity: activity)
        for p in Set(rel) { pending.append((time, p, attribution)) }
    }

    /// Apply observations made at or before `cutoff` (when the status run began) and
    /// sync with `status`. Records for files no longer in status are dropped.
    public mutating func reconcile(status: [PathChange], cutoff: Date) {
        let current = Dictionary(status.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })

        let due = pending.filter { $0.time <= cutoff }
        pending.removeAll { $0.time <= cutoff }

        struct Seen: Hashable { let path: String; let attribution: Attribution }
        var seen = Set<Seen>()
        for (time, path, attribution) in due.sorted(by: { $0.time < $1.time }) {
            // Paths absent from status are ignored files, temp files or reverts.
            guard let change = current[path] else { continue }
            baseline.removeValue(forKey: path)
            var rec = records[path] ?? FileRecord(change: change, lastSeen: time)
            switch attribution {
            case .terminal(let id): rec.owners.insert(id)
            case .ambiguous(let ids): rec.suspects.formUnion(ids)
            case .external: rec.external = true
            }
            rec.lastSeen = max(rec.lastSeen, time)
            records[path] = rec
            // Bursts of FSEvents for one save collapse into one timeline entry per batch.
            if seen.insert(Seen(path: path, attribution: attribution)).inserted {
                timeline.append(ChangeEvent(time: time, path: path, kind: change.kind, attribution: attribution))
            }
        }
        if timeline.count > timelineCap { timeline.removeFirst(timeline.count - timelineCap) }

        for path in records.keys {
            if let c = current[path] { records[path]!.change = c } else { records.removeValue(forKey: path) }
        }
        for path in baseline.keys where current[path] == nil { baseline.removeValue(forKey: path) }
        for (path, c) in current where records[path] == nil { baseline[path] = c }
    }

    // MARK: Projections

    /// Terminal groups in `order` (unknown/closed panes after, by most recent change),
    /// then Ambiguous, External, Unobserved. Empty groups are omitted.
    /// A file can appear in several groups when several sources touched it.
    public func grouped(order: [PaneID]) -> [ChangeGroup] {
        let byRecent: (FileRecord, FileRecord) -> Bool = {
            $0.lastSeen != $1.lastSeen ? $0.lastSeen > $1.lastSeen : $0.change.path < $1.change.path
        }
        var perPane: [PaneID: [FileRecord]] = [:]
        for r in records.values { for id in r.owners { perPane[id, default: []].append(r) } }
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let panes = perPane.keys.sorted { a, b in
            switch (rank[a], rank[b]) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil):
                let la = perPane[a]!.map(\.lastSeen).max()!, lb = perPane[b]!.map(\.lastSeen).max()!
                return la != lb ? la > lb : a.uuidString < b.uuidString
            }
        }
        var out = panes.map { ChangeGroup(key: .terminal($0), files: perPane[$0]!.sorted(by: byRecent)) }
        let amb = records.values.filter { !$0.suspects.isEmpty }.sorted(by: byRecent)
        if !amb.isEmpty { out.append(ChangeGroup(key: .ambiguous, files: amb)) }
        let ext = records.values.filter(\.external).sorted(by: byRecent)
        if !ext.isEmpty { out.append(ChangeGroup(key: .external, files: ext)) }
        if !baseline.isEmpty {
            let pre = baseline.values.sorted { $0.path < $1.path }
                .map { FileRecord(change: $0, lastSeen: .distantPast) }
            out.append(ChangeGroup(key: .unobserved, files: pre))
        }
        return out
    }

    // MARK: Internals

    func relativePath(_ absolute: String) -> String? {
        let prefix = repoRoot + "/"
        guard absolute.hasPrefix(prefix) else { return nil }
        let rel = String(absolute.dropFirst(prefix.count))
        if rel.isEmpty || rel == ".git" || rel.hasPrefix(".git/") { return nil }
        return rel
    }

    func attribute(at time: Date, activity: [TerminalActivity]) -> Attribution {
        let candidates = activity.filter { isBusy($0, at: time) && isInRepo($0) }.map(\.paneID)
        switch candidates.count {
        case 0: return .external
        case 1: return .terminal(candidates[0])
        default: return .ambiguous(Set(candidates))
        }
    }

    private func isBusy(_ a: TerminalActivity, at t: Date) -> Bool {
        if let since = a.openBusySince, since.addingTimeInterval(-grace) <= t { return true }
        return a.busyWindows.contains {
            $0.lowerBound.addingTimeInterval(-grace) <= t && t <= $0.upperBound.addingTimeInterval(grace)
        }
    }

    private func isInRepo(_ a: TerminalActivity) -> Bool {
        a.cwds.contains { $0 == repoRoot || $0.hasPrefix(repoRoot + "/") }
    }
}

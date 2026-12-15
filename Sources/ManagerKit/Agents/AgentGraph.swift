import Foundation

/// How a subagent ended.
public enum AgentEnd: String, Equatable, Sendable {
    case completed, failed, stopped
    /// Claude marked it finished but no end event was seen in the parent's transcript.
    case unknown
}

public struct AgentNode: Equatable, Sendable {
    public var id: String
    /// Real spawner; nil = the orchestrator (main session).
    public var parentId: String?
    public var agentType: String?
    public var description: String?
    public var model: String?
    public var depth: Int
    public var startedAt: Date?
    public var end: AgentEnd?
    public var endedAt: Date?
    /// Short end summary from a task notification, if any.
    public var summary: String?
    /// `<result>` text from the task notification (truncated). The agent's own handback,
    /// read lazily via `TranscriptReader.finalReport`, is the better source when present.
    public var notificationResult: String?

    public var isLive: Bool { end == nil }
    public var duration: TimeInterval? {
        guard let s = startedAt, let e = endedAt else { return nil }
        return max(0, e.timeIntervalSince(s))
    }
}

/// Orchestrator → subagent tree for one Claude session.
public struct AgentGraph: Equatable, Sendable {
    /// Id used for the orchestrator in views and layouts.
    public static let rootID = "__orchestrator__"

    public var nodes: [String: AgentNode]

    public init(nodes: [String: AgentNode] = [:]) { self.nodes = nodes }

    public var liveCount: Int { nodes.values.filter(\.isLive).count }
    public var closedCount: Int { nodes.count - liveCount }

    /// Build from meta files plus the transcript index.
    public static func build(metas: [String: SubagentMeta], index: TranscriptIndex) -> AgentGraph {
        var nodes: [String: AgentNode] = [:]
        for (id, meta) in metas {
            let parent = resolveParent(id: id, meta: meta, metas: metas, index: index)
            var node = AgentNode(id: id, parentId: parent,
                                 agentType: meta.agentType, description: meta.description, model: meta.model,
                                 depth: meta.spawnDepth ?? 1,
                                 startedAt: meta.toolUseId.flatMap { index.toolUseAt[$0] } ?? index.firstTimestamp[id])
            let spawner: TranscriptOwner = parent.map { .agent($0) } ?? .orchestrator
            if let tu = meta.toolUseId, let c = index.completion(for: tu, in: spawner) {
                node.endedAt = c.at
                switch c.kind {
                case .result(let isError):
                    node.end = isError ? .failed : .completed
                case .notification(let status, let summary, let result):
                    node.end = endState(forStatus: status)
                    node.summary = summary
                    node.notificationResult = result
                }
            } else if meta.finished == true {
                node.end = .unknown
            }
            nodes[id] = node
        }
        var graph = AgentGraph(nodes: nodes)
        graph.breakCycles()
        return graph
    }

    /// Spawner of `id`, nil = orchestrator.
    /// 1. `parentAgentId` in meta when present.
    /// 2. Depth ≤ 1 → orchestrator.
    /// 3. Otherwise the agent transcript(s) that issued the Agent call. Forks copy their parent's
    ///    history, so prefer a candidate one level up that is not itself a fork.
    static func resolveParent(id: String, meta: SubagentMeta, metas: [String: SubagentMeta],
                              index: TranscriptIndex) -> String? {
        if let p = meta.parentAgentId, p != id, metas[p] != nil { return p }
        let depth = meta.spawnDepth ?? 1
        guard depth > 1, let tu = meta.toolUseId else { return nil }
        let candidates: [String] = (index.toolUseOwners[tu] ?? []).compactMap {
            if case .agent(let a) = $0, a != id, metas[a] != nil { return a } else { return nil }
        }
        func rank(_ a: String) -> (Int, Int, String) {
            let m = metas[a]!
            return ((m.spawnDepth ?? 1) == depth - 1 ? 0 : 1, m.isFork == true ? 1 : 0, a)
        }
        return candidates.min { rank($0) < rank($1) }
    }

    static func endState(forStatus status: String) -> AgentEnd {
        switch status.lowercased() {
        case "completed", "complete", "success", "succeeded", "done": return .completed
        case "failed", "failure", "error", "errored": return .failed
        case "killed", "stopped", "cancelled", "canceled", "aborted", "interrupted": return .stopped
        default: return .unknown
        }
    }

    /// Corrupt or unexpected data must not hang lineage walks: any node on a cycle is re-rooted.
    private mutating func breakCycles() {
        for id in nodes.keys.sorted() {
            var seen: Set<String> = [id]
            var cur = nodes[id]?.parentId
            while let p = cur {
                if !seen.insert(p).inserted { nodes[id]?.parentId = nil; break }
                cur = nodes[p]?.parentId
            }
        }
    }

    /// Path from `id` up to (not including) the orchestrator: [self, parent, grandparent, …].
    public func lineage(of id: String) -> [AgentNode] {
        var out: [AgentNode] = []
        var cur: String? = id
        while let c = cur, let n = nodes[c], !out.contains(where: { $0.id == c }) {
            out.append(n)
            cur = n.parentId
        }
        return out
    }

    // MARK: Views

    public struct Entry: Equatable, Sendable {
        public var id: String
        /// Parent as drawn (rootID for the orchestrator).
        public var displayParent: String
        /// Live view only: real parent has closed, so this is drawn under the orchestrator.
        public var parentClosed: Bool
    }

    /// What to draw. Live view hides closed agents; the full view shows them as ghosts in place.
    public struct View: Equatable, Sendable {
        public var entries: [String: Entry]
        /// Ordered children per drawn parent (by start time, then id), including rootID.
        public var children: [String: [String]]
        public var positions: [String: TreeLayout.Position]
    }

    public func view(includeClosed: Bool) -> View {
        let visible = nodes.values.filter { includeClosed || $0.isLive }
        let shown = Set(visible.map(\.id))
        var entries: [String: Entry] = [:]
        var children: [String: [String]] = [:]
        for n in visible {
            let parentShown = n.parentId.map { shown.contains($0) } ?? false
            let display = parentShown ? n.parentId! : Self.rootID
            entries[n.id] = Entry(id: n.id, displayParent: display, parentClosed: n.parentId != nil && !parentShown)
            children[display, default: []].append(n.id)
        }
        for key in children.keys {
            children[key]!.sort { a, b in
                let (sa, sb) = (nodes[a]?.startedAt ?? .distantFuture, nodes[b]?.startedAt ?? .distantFuture)
                return sa != sb ? sa < sb : a < b
            }
        }
        return View(entries: entries, children: children,
                    positions: TreeLayout.layout(root: Self.rootID, children: children))
    }
}

/// Tidy tree layout, root on the left: depth = column, leaves take consecutive rows,
/// parents are centred on their children. Pure and deterministic.
public enum TreeLayout {
    public struct Position: Equatable, Sendable {
        public var depth: Int
        public var row: Double
    }

    public static func layout(root: String, children: [String: [String]]) -> [String: Position] {
        var out: [String: Position] = [:]
        var nextRow = 0.0
        func place(_ id: String, _ depth: Int) -> Double {
            let kids = (children[id] ?? []).filter { out[$0] == nil && $0 != id }
            out[id] = Position(depth: depth, row: 0) // reserve before recursing (cycle guard)
            let row: Double
            if kids.isEmpty {
                row = nextRow
                nextRow += 1
            } else {
                let rows = kids.map { place($0, depth + 1) }
                row = (rows.first! + rows.last!) / 2
            }
            out[id]!.row = row
            return row
        }
        _ = place(root, 0)
        return out
    }
}

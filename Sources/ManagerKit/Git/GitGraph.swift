import Foundation

/// A ref decorating a commit in the graph.
public struct GitRef: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case localBranch, remoteBranch, tag, head }
    public let name: String
    public let kind: Kind
    /// True for the branch HEAD points at (or the bare HEAD ref when detached).
    public let isHead: Bool

    public init(name: String, kind: Kind, isHead: Bool = false) {
        self.name = name
        self.kind = kind
        self.isHead = isHead
    }

    /// Parse a `%D` decoration produced with `--decorate=full`, e.g.
    /// `HEAD -> refs/heads/main, refs/remotes/origin/main, tag: refs/tags/v1`.
    public static func parseDecoration(_ s: String) -> [GitRef] {
        var refs: [GitRef] = []
        for raw in s.components(separatedBy: ", ") {
            let item = raw.trimmingCharacters(in: .whitespaces)
            if item.isEmpty { continue }
            if item.hasPrefix("HEAD -> ") {
                if let r = classify(String(item.dropFirst("HEAD -> ".count)), isHead: true) { refs.append(r) }
            } else if item == "HEAD" {
                refs.append(GitRef(name: "HEAD", kind: .head, isHead: true))
            } else if item.hasPrefix("tag: ") {
                if let r = classify(String(item.dropFirst("tag: ".count)), isHead: false) { refs.append(r) }
            } else if let r = classify(item, isHead: false) {
                refs.append(r)
            }
        }
        return refs
    }

    private static func classify(_ full: String, isHead: Bool) -> GitRef? {
        let prefixes: [(String, Kind)] = [("refs/heads/", .localBranch), ("refs/remotes/", .remoteBranch),
                                          ("refs/tags/", .tag)]
        for (p, kind) in prefixes where full.hasPrefix(p) {
            let name = String(full.dropFirst(p.count))
            // Symbolic remote HEADs (origin/HEAD) just duplicate the default branch.
            if kind == .remoteBranch && name.hasSuffix("/HEAD") { return nil }
            return GitRef(name: name, kind: kind, isHead: isHead)
        }
        return nil // refs/stash, notes, etc.
    }
}

/// A commit with its parents and decorations, for drawing a graph.
public struct GitGraphCommit: Equatable, Sendable {
    public let hash: String
    public let parents: [String]
    public let refs: [GitRef]
    public let subject: String
    public let relativeDate: String
    public let author: String

    public init(hash: String, parents: [String], refs: [GitRef] = [], subject: String,
                relativeDate: String = "", author: String = "") {
        self.hash = hash
        self.parents = parents
        self.refs = refs
        self.subject = subject
        self.relativeDate = relativeDate
        self.author = author
    }

    public var shortHash: String { String(hash.prefix(7)) }
}

/// One row of a laid-out commit graph. Lanes are columns; `color` values are stable per lane
/// lifetime so a branch keeps its colour from top to bottom.
public struct GraphRow: Equatable, Sendable {
    public struct Edge: Equatable, Sendable {
        public let lane: Int
        public let color: Int
    }
    /// Column of the commit's node.
    public let column: Int
    public let color: Int
    /// Lanes arriving from the row above that end at this node (children → this commit).
    public let incoming: [Edge]
    /// Lanes leaving this node toward the row below (this commit → parents).
    public let outgoing: [Edge]
    /// Lanes that pass straight through this row without touching the node.
    public let passing: [Edge]
    /// Number of lanes this row spans (for width).
    public var width: Int {
        ([column] + incoming.map(\.lane) + outgoing.map(\.lane) + passing.map(\.lane)).max()! + 1
    }
}

public enum GraphLayout {
    /// Assign lanes to commits listed newest-first (each child before its parents, as
    /// `git log --topo-order` guarantees). Parents missing from the list (history cut off)
    /// simply run off the bottom.
    public static func layout(_ commits: [(id: String, parents: [String])]) -> [GraphRow] {
        var lanes: [String?] = []   // what commit each lane is waiting for
        var colors: [Int] = []
        var nextColor = 0
        var rows: [GraphRow] = []
        rows.reserveCapacity(commits.count)

        func allocate(_ id: String) -> Int {
            let c = nextColor
            nextColor += 1
            if let free = lanes.firstIndex(where: { $0 == nil }) {
                lanes[free] = id
                colors[free] = c
                return free
            }
            lanes.append(id)
            colors.append(c)
            return lanes.count - 1
        }

        for commit in commits {
            let waiting = lanes.indices.filter { lanes[$0] == commit.id }
            let column = waiting.first ?? allocate(commit.id)
            let color = colors[column]
            let incoming = waiting.map { GraphRow.Edge(lane: $0, color: colors[$0]) }
            let before = lanes

            // The node consumes every lane waiting for it, including one just allocated for it.
            for i in waiting { lanes[i] = nil }
            lanes[column] = nil

            var outgoing: [GraphRow.Edge] = []
            for (n, parent) in commit.parents.enumerated() {
                if n == 0 {
                    // First parent continues the commit's own lane unless it's already tracked
                    // elsewhere (then this lane merges into that one).
                    if let existing = lanes.firstIndex(where: { $0 == parent }) {
                        outgoing.append(.init(lane: existing, color: colors[existing]))
                    } else {
                        lanes[column] = parent
                        outgoing.append(.init(lane: column, color: color))
                    }
                } else if let existing = lanes.firstIndex(where: { $0 == parent }) {
                    outgoing.append(.init(lane: existing, color: colors[existing]))
                } else {
                    let lane = allocate(parent)
                    outgoing.append(.init(lane: lane, color: colors[lane]))
                }
            }

            let touched = Set(waiting + outgoing.map(\.lane))
            let passing = before.indices
                .filter { before[$0] != nil && !touched.contains($0) && lanes[$0] == before[$0] }
                .map { GraphRow.Edge(lane: $0, color: colors[$0]) }

            rows.append(GraphRow(column: column, color: color, incoming: incoming,
                                 outgoing: outgoing, passing: passing))
            while let last = lanes.last, last == nil { lanes.removeLast(); colors.removeLast() }
        }
        return rows
    }
}

extension GitRepo {
    /// Recent history across local branches, remote branches and tags (not stash), in
    /// topological order so every child precedes its parents.
    public static func graph(_ root: String, count: Int = 80) -> [GitGraphCommit] {
        guard let r = ProcessRunner.run(ProcessRunner.gitPath,
                                        ["--no-optional-locks", "log", "--topo-order", "--decorate=full",
                                         "-n", "\(count)", "--branches", "--remotes", "--tags", "HEAD",
                                         "--format=%H\(unitSep)%P\(unitSep)%D\(unitSep)%s\(unitSep)%cr\(unitSep)%an\(recordSep)"],
                                        cwd: root), r.status == 0 else { return [] }
        return parseGraph(r.text)
    }

    static func parseGraph(_ text: String) -> [GitGraphCommit] {
        text.components(separatedBy: recordSep).compactMap { rec in
            let f = rec.trimmingCharacters(in: .newlines).components(separatedBy: unitSep)
            guard f.count == 6, !f[0].isEmpty else { return nil }
            return GitGraphCommit(hash: f[0], parents: f[1].split(separator: " ").map(String.init),
                                  refs: GitRef.parseDecoration(f[2]), subject: f[3],
                                  relativeDate: f[4], author: f[5])
        }
    }
}

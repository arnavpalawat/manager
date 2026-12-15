/// One changed path, merging its staged and unstaged sides: the unit of change attribution.
public struct PathChange: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case modified, added, deleted, untracked, conflicted
        case renamed(from: String)
    }

    public var path: String
    public var kind: Kind

    public init(path: String, kind: Kind) { self.path = path; self.kind = kind }

    /// Porcelain-style letter, for `Theme.gitColor`.
    public var code: Character {
        switch kind {
        case .modified: return "M"
        case .added: return "A"
        case .deleted: return "D"
        case .untracked: return "?"
        case .conflicted: return "U"
        case .renamed: return "R"
        }
    }
}

extension GitStatus {
    /// Each dirty path once, in status order. A path both staged and unstaged takes the
    /// strongest kind: deleted > renamed > added > modified.
    public var pathChanges: [PathChange] {
        var order: [String] = []
        var byPath: [String: PathChange] = [:]
        func merge(_ c: PathChange) {
            guard let old = byPath[c.path] else { order.append(c.path); byPath[c.path] = c; return }
            if Self.rank(c.kind) > Self.rank(old.kind) { byPath[c.path] = c }
        }
        for f in staged + unstaged {
            let kind: PathChange.Kind
            switch f.code {
            case "D": kind = .deleted
            case "R", "C": kind = f.origPath.map { .renamed(from: $0) } ?? .modified
            case "A": kind = .added
            default: kind = .modified
            }
            merge(PathChange(path: f.path, kind: kind))
        }
        for p in conflicted { merge(PathChange(path: p, kind: .conflicted)) }
        for p in untracked { merge(PathChange(path: p, kind: .untracked)) }
        return order.map { byPath[$0]! }
    }

    private static func rank(_ k: PathChange.Kind) -> Int {
        switch k {
        case .modified, .untracked: return 0
        case .added: return 1
        case .renamed: return 2
        case .deleted: return 3
        case .conflicted: return 4
        }
    }
}

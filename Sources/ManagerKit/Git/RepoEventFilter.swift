import Foundation

/// Decides which file-system events in a repo are worth a `git status`.
/// Keeps builds (which write constantly to ignored dirs) from triggering refresh storms.
public struct RepoEventFilter: Sendable {
    public let root: String
    /// Gitignored top-level names (e.g. node_modules, .build).
    public let ignoredTopLevel: Set<String>

    /// Git internals that change without affecting status.
    static let noisyGitDirs = [".git/objects", ".git/logs", ".git/lfs", ".git/hooks"]

    public init(root: String, ignoredTopLevel: Set<String>) {
        self.root = root.hasSuffix("/") ? String(root.dropLast()) : root
        self.ignoredTopLevel = ignoredTopLevel
    }

    /// Build from a live directory, asking git which top-level entries are ignored.
    public static func forRepo(_ root: String) -> RepoEventFilter {
        let ignored = DirectoryLister.list(root).filter(\.isIgnored).map(\.name)
        return RepoEventFilter(root: root, ignoredTopLevel: Set(ignored))
    }

    public func isRelevant(_ path: String) -> Bool {
        let p = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard p.hasPrefix(root) else { return false }
        if p == root { return true }
        guard p.dropFirst(root.count).first == "/" else { return false } // sibling like /repo-other
        let rel = String(p.dropFirst(root.count + 1))
        for noisy in Self.noisyGitDirs where rel == noisy || rel.hasPrefix(noisy + "/") { return false }
        let top = rel.split(separator: "/", maxSplits: 1).first.map(String.init) ?? rel
        return !ignoredTopLevel.contains(top)
    }

    public func anyRelevant(_ paths: [String]) -> Bool { paths.contains(where: isRelevant) }
}

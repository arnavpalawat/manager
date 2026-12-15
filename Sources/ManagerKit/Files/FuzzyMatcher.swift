import Foundation

/// Subsequence fuzzy matcher for ⌘P, in the spirit of VS Code's quick open.
public enum FuzzyMatcher {
    /// Score `candidate` (a relative path) for `query`; nil = no match. Higher is better.
    /// Bonuses: matches in the file name, consecutive runs, word/segment starts; shorter paths win ties.
    public static func score(_ query: String, _ candidate: String) -> Int? {
        let q = Array(query.lowercased().utf8).filter { $0 != 32 }
        guard !q.isEmpty else { return 0 }
        let c = Array(candidate.utf8)
        let lower = c.map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 }
        let nameStart = (c.lastIndex(of: 47) ?? -1) + 1 // after last '/'

        // Greedy matching is leftmost, so a folder named like the file
        // (Layout/LayoutTree.swift) would steal the match from the file name.
        // Try the file name alone too and keep the better result.
        let full = greedy(q, c, lower, from: 0, nameStart: nameStart)
        let nameOnly = nameStart > 0 ? greedy(q, c, lower, from: nameStart, nameStart: nameStart) : nil
        guard let best = [full, nameOnly].compactMap({ $0 }).max() else { return nil }
        return best * 100 - c.count
    }

    private static func greedy(_ q: [UInt8], _ c: [UInt8], _ lower: [UInt8], from start: Int, nameStart: Int) -> Int? {
        var score = 0
        var qi = 0
        var prev = -2
        for i in start..<lower.count where qi < q.count {
            guard lower[i] == q[qi] else { continue }
            var s = 1
            if i == prev + 1 { s += 5 }                       // consecutive
            if i >= nameStart { s += 3 }                      // inside file name
            if i == 0 || [47, 95, 45, 46, 32].contains(c[i - 1]) { s += 4 } // segment/word start
            else if c[i] >= 65 && c[i] <= 90 { s += 3 }      // camelCase hump
            score += s
            prev = i
            qi += 1
        }
        return qi == q.count ? score : nil
    }

    /// Top `limit` matches, best first.
    public static func rank(_ query: String, _ candidates: [String], limit: Int = 50) -> [String] {
        if query.trimmingCharacters(in: .whitespaces).isEmpty { return Array(candidates.prefix(limit)) }
        var scored: [(String, Int)] = []
        for c in candidates { if let s = score(query, c) { scored.append((c, s)) } }
        scored.sort { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
        return scored.prefix(limit).map(\.0)
    }
}

/// Files under a root for quick-open. Built on demand, never cached.
public enum FileIndex {
    public static let maxFiles = 50_000

    public static func files(under root: String) -> [String] {
        // In a repo, git knows exactly which files matter (tracked + untracked, not ignored).
        if let r = ProcessRunner.run(ProcessRunner.gitPath,
                                     ["ls-files", "-z", "--cached", "--others", "--exclude-standard"], cwd: root),
           r.status == 0 {
            // (git can list a path twice, e.g. during merges.) Plain loop on purpose:
            // a lazy filter with a mutating predicate may evaluate it twice and drop everything.
            var seen = Set<String>()
            var out: [String] = []
            for part in r.text.split(separator: "\0") where out.count < maxFiles {
                let s = String(part)
                if seen.insert(s).inserted { out.append(s) }
            }
            return out
        }
        // Fallback: walk the tree, skipping hidden folders and common heavy dirs.
        let skip: Set<String> = ["node_modules", "build", "dist", "target", "DerivedData", "Pods"]
        var out: [String] = []
        // Path-based enumerator yields paths relative to root (immune to /var → /private/var).
        guard let e = FileManager.default.enumerator(atPath: root) else { return [] }
        while let rel = e.nextObject() as? String {
            let name = (rel as NSString).lastPathComponent
            let isDir = (e.fileAttributes?[.type] as? FileAttributeType) == .typeDirectory
            if name.hasPrefix(".") || skip.contains(name) {
                if isDir { e.skipDescendants() }
                continue
            }
            if isDir { continue }
            out.append(rel)
            if out.count >= maxFiles { break }
        }
        return out
    }
}

import Foundation

public struct DirEntry: Equatable, Sendable {
    public let path: String
    public let name: String
    public let isDirectory: Bool
    /// Matched by .gitignore (shown dimmed, VS Code style).
    public var isIgnored: Bool
}

/// Lists one directory level (lazy explorer), folders first, natural sort order.
/// Synchronous and side-effect free; callers decide which thread runs it.
public enum DirectoryLister {
    /// Never shown at all.
    public static let hiddenNames: Set<String> = [".git", ".DS_Store"]

    /// - Parameter insideIgnored: `dir` itself is gitignored. Git never re-includes
    ///   paths under an excluded directory, so every entry is ignored and git isn't run.
    public static func list(_ dir: String, insideIgnored: Bool = false) -> [DirEntry] {
        let fm = FileManager.default
        // One bulk fetch (getattrlistbulk) instead of a stat per entry.
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let urls = try? fm.contentsOfDirectory(at: URL(fileURLWithPath: dir, isDirectory: true),
                                                     includingPropertiesForKeys: keys) else { return [] }
        var entries: [DirEntry] = []
        entries.reserveCapacity(urls.count)
        for url in urls {
            let name = url.lastPathComponent
            guard !hiddenNames.contains(name) else { continue }
            let path = (dir as NSString).appendingPathComponent(name)
            let values = try? url.resourceValues(forKeys: Set(keys))
            var isDir = values?.isDirectory ?? false
            if values?.isSymbolicLink == true {
                // Follow symlinks so a linked folder is browsable like VS Code; skip broken links.
                var target: ObjCBool = false
                guard fm.fileExists(atPath: path, isDirectory: &target) else { continue }
                isDir = target.boolValue
            }
            entries.append(DirEntry(path: path, name: name, isDirectory: isDir, isIgnored: insideIgnored))
        }
        entries.sort {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        if !insideIgnored, isInsideGitRepo(dir) { markIgnored(&entries, in: dir) }
        return entries
    }

    /// Walks up looking for `.git` (a folder, or a file for worktrees/submodules).
    /// A few stats instead of spawning git for directories outside any repo.
    public static func isInsideGitRepo(_ dir: String) -> Bool {
        var current = (dir as NSString).standardizingPath
        while true {
            if FileManager.default.fileExists(atPath: (current as NSString).appendingPathComponent(".git")) {
                return true
            }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current || parent.isEmpty { return false }
            current = parent
        }
    }

    /// One `git check-ignore` call per listed directory: exact gitignore semantics
    /// (nested files, global excludes) without reimplementing them.
    static func markIgnored(_ entries: inout [DirEntry], in dir: String) {
        guard !entries.isEmpty else { return }
        let input = entries.map(\.name).joined(separator: "\0") + "\0"
        guard let r = ProcessRunner.run(ProcessRunner.gitPath, ["check-ignore", "-z", "--stdin"],
                                        cwd: dir, stdin: Data(input.utf8)),
              r.status == 0 || r.status == 1 // 1 = nothing ignored; 128 = not a repo
        else { return }
        let ignored = Set(r.text.split(separator: "\0").map(String.init))
        guard !ignored.isEmpty else { return }
        for i in entries.indices where ignored.contains(entries[i].name) {
            entries[i].isIgnored = true
        }
    }
}

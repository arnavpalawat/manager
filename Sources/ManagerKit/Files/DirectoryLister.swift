import Foundation

public struct DirEntry: Equatable, Sendable {
    public let path: String
    public let name: String
    public let isDirectory: Bool
    /// Matched by .gitignore (shown dimmed, VS Code style).
    public var isIgnored: Bool
}

/// Lists one directory level (lazy explorer), folders first, natural sort order.
public enum DirectoryLister {
    /// Never shown at all.
    public static let hiddenNames: Set<String> = [".git", ".DS_Store"]

    public static func list(_ dir: String) -> [DirEntry] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return [] }
        var entries: [DirEntry] = []
        entries.reserveCapacity(names.count)
        for name in names where !hiddenNames.contains(name) {
            let path = (dir as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            // fileExists follows symlinks, so a symlinked folder is browsable like VS Code.
            guard fm.fileExists(atPath: path, isDirectory: &isDir) else { continue }
            entries.append(DirEntry(path: path, name: name, isDirectory: isDir.boolValue, isIgnored: false))
        }
        entries.sort {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        markIgnored(&entries, in: dir)
        return entries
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

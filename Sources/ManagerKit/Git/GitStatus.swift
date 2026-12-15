import Foundation

public struct GitFileChange: Equatable, Sendable {
    public let path: String
    /// Source path for renames/copies.
    public let origPath: String?
    /// Porcelain status letter: M, A, D, R, C, T.
    public let code: Character
}

public struct GitCommit: Equatable, Sendable {
    public let hash: String
    public let subject: String
    public let relativeDate: String
    public let author: String
}

public struct GitStatus: Equatable, Sendable {
    /// Branch name; nil when HEAD is detached.
    public var branch: String?
    public var oid: String?
    public var upstream: String?
    public var ahead = 0
    public var behind = 0
    public var staged: [GitFileChange] = []
    public var unstaged: [GitFileChange] = []
    public var untracked: [String] = []
    public var conflicted: [String] = []

    public var isDirty: Bool { !staged.isEmpty || !unstaged.isEmpty || !untracked.isEmpty || !conflicted.isEmpty }
    public var changeCount: Int { staged.count + unstaged.count + untracked.count + conflicted.count }

    public init() {}

    /// Parse `git status --porcelain=v2 --branch -z` output.
    public static func parse(_ data: Data) -> GitStatus {
        var s = GitStatus()
        let fields = data.split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
        var i = 0
        while i < fields.count {
            let line = fields[i]
            i += 1
            guard let kind = line.first else { continue }
            switch kind {
            case "#":
                parseHeader(line, into: &s)
            case "1":
                // 1 XY sub mH mI mW hH hI path   (path may contain spaces)
                let parts = line.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: false)
                guard parts.count == 9 else { continue }
                addChange(xy: parts[1], path: String(parts[8]), orig: nil, into: &s)
            case "2":
                // 2 XY sub mH mI mW hH hI Xscore path \0 origPath
                let parts = line.split(separator: " ", maxSplits: 9, omittingEmptySubsequences: false)
                guard parts.count == 10 else { continue }
                let orig = i < fields.count ? fields[i] : nil
                i += 1
                addChange(xy: parts[1], path: String(parts[9]), orig: orig, into: &s)
            case "u":
                // u XY sub m1 m2 m3 mW h1 h2 h3 path
                let parts = line.split(separator: " ", maxSplits: 10, omittingEmptySubsequences: false)
                guard parts.count == 11 else { continue }
                s.conflicted.append(String(parts[10]))
            case "?":
                s.untracked.append(String(line.dropFirst(2)))
            default:
                continue // "!" ignored entries and anything unknown
            }
        }
        return s
    }

    private static func parseHeader(_ line: String, into s: inout GitStatus) {
        let parts = line.split(separator: " ", maxSplits: 2)
        guard parts.count >= 3 else { return }
        let value = String(parts[2])
        switch parts[1] {
        case "branch.oid": s.oid = value == "(initial)" ? nil : value
        case "branch.head": s.branch = value == "(detached)" ? nil : value
        case "branch.upstream": s.upstream = value
        case "branch.ab":
            let ab = value.split(separator: " ")
            if ab.count == 2 {
                s.ahead = Int(ab[0].dropFirst()) ?? 0
                s.behind = Int(ab[1].dropFirst()) ?? 0
            }
        default: break
        }
    }

    private static func addChange(xy: Substring, path: String, orig: String?, into s: inout GitStatus) {
        let chars = Array(xy)
        guard chars.count == 2 else { return }
        if chars[0] != "." { s.staged.append(GitFileChange(path: path, origPath: orig, code: chars[0])) }
        if chars[1] != "." { s.unstaged.append(GitFileChange(path: path, origPath: orig, code: chars[1])) }
    }
}

/// Thin wrapper over the git CLI. All reads use --no-optional-locks so the
/// watcher never contends for index.lock with git commands the user runs.
public enum GitRepo {
    static let unitSep = "\u{1f}", recordSep = "\u{1e}"

    /// Top-level directory of the repo containing `path`, or nil.
    public static func root(for path: String) -> String? {
        guard let r = ProcessRunner.run(ProcessRunner.gitPath, ["rev-parse", "--show-toplevel"], cwd: path),
              r.status == 0 else { return nil }
        let s = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    public static func status(_ root: String) -> GitStatus? {
        guard let r = ProcessRunner.run(ProcessRunner.gitPath,
                                        ["--no-optional-locks", "status", "--porcelain=v2", "--branch", "-z"],
                                        cwd: root), r.status == 0 else { return nil }
        return GitStatus.parse(r.stdout)
    }

    public static func log(_ root: String, count: Int = 8) -> [GitCommit] {
        guard let r = ProcessRunner.run(ProcessRunner.gitPath,
                                        ["--no-optional-locks", "log", "-n", "\(count)",
                                         "--format=%h\(unitSep)%s\(unitSep)%cr\(unitSep)%an\(recordSep)"],
                                        cwd: root), r.status == 0 else { return [] }
        return parseLog(r.text)
    }

    static func parseLog(_ text: String) -> [GitCommit] {
        text.components(separatedBy: recordSep).compactMap { rec in
            let f = rec.trimmingCharacters(in: .newlines).components(separatedBy: unitSep)
            guard f.count == 4 else { return nil }
            return GitCommit(hash: f[0], subject: f[1], relativeDate: f[2], author: f[3])
        }
    }
}

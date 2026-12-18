import Foundation

// A per-repo coordination channel for agents (and people) working in the same project.
//
// Storage: one append-only JSONL log at `<git-common-dir>/manager/channel.jsonl`, so every
// worktree of a repo shares it, it is never committed, and it never shows in the file tree.
// State (who holds which claim) is not stored anywhere: it is folded from the log on read.

/// Who wrote an event. Identity for liveness is (pid, start): a claim is only held while that
/// exact process is alive, so a crashed agent can't lock files forever, and a reused pid can't
/// inherit someone else's claims.
public struct ChannelAuthor: Codable, Equatable, Hashable, Sendable {
    /// Display name: the Claude session's name, or `$USER` for a person.
    public var name: String
    /// Claude session id, when the author is a Claude session.
    public var session: String?
    public var pid: Int32
    /// Process start time (seconds since 1970).
    public var start: Double

    public init(name: String, session: String?, pid: Int32, start: Double) {
        self.name = name; self.session = session; self.pid = pid; self.start = start
    }

    /// Same agent: the same Claude session, or else the same process.
    public func isSame(as other: ChannelAuthor) -> Bool {
        if let s = session, let o = other.session { return s == o }
        return pid == other.pid && abs(start - other.start) < 1
    }
}

public struct ChannelEvent: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case post, claim, release }
    public var v = 1
    public var ts: Double
    public var kind: Kind
    public var author: ChannelAuthor
    public var text: String?
    /// Repo-relative paths (claim/release). An empty release means "everything I hold".
    public var paths: [String]?

    public init(ts: Double = Date().timeIntervalSince1970, kind: Kind, author: ChannelAuthor,
                text: String? = nil, paths: [String]? = nil) {
        self.ts = ts; self.kind = kind; self.author = author; self.text = text; self.paths = paths
    }
}

public struct ChannelClaim: Equatable, Sendable {
    public var path: String
    public var owner: ChannelAuthor
    public var ts: Double
    public var note: String?
}

public enum Channel {
    public static let maxTextLength = 2_000
    public static let maxPaths = 64

    // MARK: Paths

    /// Normalises a path to repo-relative form, or nil if it lies outside `toplevel`.
    /// Claims are repo-relative so they apply across worktrees: the same file edited in two
    /// worktrees of one repo is still the same logical file (and the same future merge conflict).
    public static func relative(_ path: String, toplevel: String, cwd: String? = nil) -> String? {
        let abs = path.hasPrefix("/") ? path : ((cwd ?? toplevel) as NSString).appendingPathComponent(path)
        let p = canonical(abs), root = canonical(toplevel)
        if p == root { return "." }
        guard p.hasPrefix(root + "/") else { return nil }
        return String(p.dropFirst(root.count + 1))
    }

    /// Standardised, with symlinks resolved as far as the path exists (new files resolve via their parent).
    static func canonical(_ path: String) -> String {
        let std = (path as NSString).standardizingPath
        if let r = realpath(std, nil) { defer { free(r) }; return String(cString: r) }
        let parent = (std as NSString).deletingLastPathComponent
        guard parent != std, parent != "/" else { return std }
        return (canonical(parent) as NSString).appendingPathComponent((std as NSString).lastPathComponent)
    }

    /// A claim on a folder covers everything under it; "." covers the whole repo.
    public static func covers(_ claimed: String, _ path: String) -> Bool {
        claimed == "." || claimed == path || path.hasPrefix(claimed + "/")
    }

    // MARK: Folding

    /// Current claims, oldest first. A claim is granted only if no *other live* author already
    /// holds an overlapping path at that point in the log, so when two agents race to claim the
    /// same file, the one whose line landed first wins for both of them.
    public static func claims(_ events: [ChannelEvent], isAlive: (ChannelAuthor) -> Bool) -> [ChannelClaim] {
        var held: [ChannelClaim] = []
        var alive: [ChannelAuthor: Bool] = [:]
        func live(_ a: ChannelAuthor) -> Bool {
            if let v = alive[a] { return v }
            let v = isAlive(a); alive[a] = v; return v
        }
        for e in events {
            switch e.kind {
            case .post:
                continue
            case .claim:
                for path in e.paths ?? [] {
                    let blocked = held.contains {
                        !$0.owner.isSame(as: e.author) && live($0.owner)
                            && (covers($0.path, path) || covers(path, $0.path))
                    }
                    guard !blocked else { continue }
                    held.removeAll { $0.owner.isSame(as: e.author) && $0.path == path }
                    held.append(ChannelClaim(path: path, owner: e.author, ts: e.ts, note: e.text))
                }
            case .release:
                let paths = e.paths ?? []
                held.removeAll { c in
                    c.owner.isSame(as: e.author) && (paths.isEmpty || paths.contains { covers($0, c.path) })
                }
            }
        }
        return held.filter { live($0.owner) }
    }

    /// Shrinks a batch of events without changing the claim state a reader ends up believing,
    /// whatever claims the reader already held before the batch. Posts and releases are never
    /// removed and order is kept. A claimed path is dropped only when it is superseded: that
    /// author's next event touching the path is a claim of exactly it, a release covering it, or a
    /// release-all, and no other author's claim or release touches an overlapping path in between
    /// (so who held what at each step of `claims`' first-come rule is unchanged).
    public static func collapse(_ events: [ChannelEvent]) -> [ChannelEvent] {
        func overlaps(_ a: String, _ b: String) -> Bool { covers(a, b) || covers(b, a) }
        func superseded(_ path: String, from i: Int) -> Bool {
            let author = events[i].author
            for e in events[(i + 1)...] where e.kind != .post {
                let paths = e.paths ?? []
                if e.author.isSame(as: author) {
                    if e.kind == .release && paths.isEmpty { return true }
                    guard paths.contains(where: { overlaps($0, path) }) else { continue }
                    return e.kind == .claim ? paths.contains(path) : paths.contains { covers($0, path) }
                }
                if paths.contains(where: { overlaps($0, path) }) { return false }
            }
            return false
        }
        var out: [ChannelEvent] = []
        for (i, e) in events.enumerated() {
            guard e.kind == .claim, let paths = e.paths, !paths.isEmpty else { out.append(e); continue }
            let kept = paths.filter { !superseded($0, from: i) }
            guard !kept.isEmpty else { continue }
            var k = e; k.paths = kept; out.append(k)
        }
        return out
    }

    /// The claim held by someone other than `me` that covers `path`, if any.
    public static func conflict(for path: String, me: ChannelAuthor?, in claims: [ChannelClaim]) -> ChannelClaim? {
        claims.first { c in
            !(me.map { c.owner.isSame(as: $0) } ?? false) && (covers(c.path, path) || covers(path, c.path))
        }
    }

    // MARK: Rendering

    /// One line per event, for `mgr read` and for injecting into an agent's context.
    public static func render(_ e: ChannelEvent, now: Double = Date().timeIntervalSince1970,
                              compact: Bool = false) -> String {
        let when = age(now - e.ts, compact: compact)
        switch e.kind {
        case .post:
            return "[\(when)] \(e.author.name): \(e.text ?? "")"
        case .claim:
            let note = e.text.map { " — \($0)" } ?? ""
            return "[\(when)] \(e.author.name) claimed \((e.paths ?? []).joined(separator: ", "))\(note)"
        case .release:
            let what = (e.paths ?? []).isEmpty ? "all their claims" : (e.paths ?? []).joined(separator: ", ")
            return "[\(when)] \(e.author.name) released \(what)"
        }
    }

    static func age(_ seconds: Double, compact: Bool = false) -> String {
        let s = max(0, Int(seconds))
        let ago = compact ? "" : " ago"
        if s < 60 { return "\(s)s\(ago)" }
        if s < 3600 { return "\(s / 60)m\(ago)" }
        if s < 86_400 { return "\(s / 3600)h\(ago)" }
        return "\(s / 86_400)d\(ago)"
    }

    /// Single line, printable, length-capped: log text ends up in other agents' context and
    /// in terminals, so it must not carry control sequences or fake extra lines.
    public static func clean(_ s: String, max: Int = maxTextLength) -> String {
        var out = ""
        for scalar in s.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .unassigned, .privateUse, .surrogate, .lineSeparator, .paragraphSeparator:
                out.append(" ")
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        let trimmed = out.trimmingCharacters(in: .whitespaces)
        return trimmed.count > max ? String(trimmed.prefix(max)) + "…" : trimmed
    }
}

/// The on-disk log. Every append is one `write(2)` on an `O_APPEND` descriptor, so concurrent
/// writers from different processes never interleave within a line on a local filesystem.
public struct ChannelLog: Sendable {
    public let url: URL

    public init(url: URL) { self.url = url }

    /// `<git-common-dir>/manager/channel.jsonl` for the repo containing `dir`.
    public static func forRepo(commonDir: String) -> ChannelLog {
        ChannelLog(url: URL(fileURLWithPath: commonDir).appendingPathComponent("manager/channel.jsonl"))
    }

    public var directory: URL { url.deletingLastPathComponent() }

    public func append(_ event: ChannelEvent) throws {
        var e = event
        e.text = e.text.map { Channel.clean($0) }
        e.author.name = Channel.clean(e.author.name, max: 80)
        e.paths = e.paths.map { Array($0.prefix(Channel.maxPaths)).map { Channel.clean($0, max: 1024) } }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var line = try encoder.encode(e)
        line.append(0x0A)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        let n = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard n == line.count else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// Events from byte `offset` on, plus the offset just past the last complete line.
    /// A line still being written (no trailing newline yet) is left for the next read;
    /// lines that don't decode (corrupt, or a future format) are skipped.
    public func read(from offset: UInt64 = 0) -> (events: [ChannelEvent], end: UInt64) {
        guard let h = try? FileHandle(forReadingFrom: url) else { return ([], offset) }
        defer { try? h.close() }
        guard (try? h.seek(toOffset: offset)) != nil, let data = try? h.readToEnd(), !data.isEmpty else {
            return ([], offset)
        }
        guard let lastNL = data.lastIndex(of: 0x0A) else { return ([], offset) }
        let complete = data[data.startIndex...lastNL]
        let decoder = JSONDecoder()
        let events = complete.split(separator: 0x0A).compactMap { try? decoder.decode(ChannelEvent.self, from: Data($0)) }
        return (events, offset + UInt64(complete.count))
    }

    /// Current end of the log (0 when it doesn't exist yet).
    public var size: UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.uint64Value ?? 0
    }
}

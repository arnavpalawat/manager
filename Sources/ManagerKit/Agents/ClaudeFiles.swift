import Foundation

// Claude Code's on-disk session files. These formats are internal and undocumented,
// so every field except the ones we key on is optional and unknown keys are ignored.
// If decoding fails the feature just stays hidden for that terminal.

/// `~/.claude/sessions/<pid>.json`
public struct ClaudeSessionRecord: Decodable, Equatable, Sendable {
    public let pid: Int32
    public let sessionId: String
    public var cwd: String?
    public var name: String?
    public var status: String?
    public var version: String?
    /// Milliseconds since 1970 when the session started.
    public var startedAt: Double?
}

/// `<session>/subagents/agent-<id>.meta.json`
public struct SubagentMeta: Decodable, Equatable, Sendable {
    public var agentType: String?
    public var description: String?
    /// The parent's Agent `tool_use` id: the edge to whoever spawned this agent.
    public var toolUseId: String?
    /// Present on some agents (e.g. forks): the spawning agent's id, authoritative when set.
    public var parentAgentId: String?
    public var isFork: Bool?
    public var spawnDepth: Int?
    public var finished: Bool?
    public var model: String?
}

/// Locates Claude Code files under a root (normally `~/.claude`).
public struct ClaudeFiles: Sendable {
    public let root: URL

    public init(root: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")) {
        self.root = root
    }

    /// Session ids are used as path components; only accept a conservative character set.
    public static func isSafeID(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 128 && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// The session record for `pid`, if it decodes, names that pid, and isn't stale.
    /// `processStart` guards against pid reuse: a file left by a dead session must not
    /// be attributed to an unrelated process that later received the same pid.
    public func session(pid: Int32, processStart: (Int32) -> Double? = { ProcessTree.startTime(of: $0) }) -> ClaudeSessionRecord? {
        let url = root.appendingPathComponent("sessions/\(pid).json")
        guard let data = try? Data(contentsOf: url),
              let rec = try? JSONDecoder().decode(ClaudeSessionRecord.self, from: data),
              rec.pid == pid, Self.isSafeID(rec.sessionId) else { return nil }
        if let startedMs = rec.startedAt, let procStart = processStart(pid) {
            // The process must have started before (or at) the session it claims to own.
            guard procStart <= startedMs / 1000 + 2 else { return nil }
        }
        return rec
    }

    /// First Claude session found in the process subtree rooted at `shellPid`.
    public func session(inSubtreeOf shellPid: Int32,
                        children: (Int32) -> [Int32] = { ProcessTree.liveChildren(of: $0) },
                        processStart: (Int32) -> Double? = { ProcessTree.startTime(of: $0) }) -> ClaudeSessionRecord? {
        for pid in ProcessTree.subtree(of: shellPid, children: children) {
            if let rec = session(pid: pid, processStart: processStart) { return rec }
        }
        return nil
    }

    /// `projects/<any>/<sessionId>.jsonl` — found by search so we never re-derive Claude's cwd→slug rule.
    public func transcript(sessionId: String) -> URL? {
        guard Self.isSafeID(sessionId) else { return nil }
        let projects = root.appendingPathComponent("projects")
        guard let dirs = try? FileManager.default.contentsOfDirectory(
            at: projects, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return nil }
        for dir in dirs {
            let candidate = dir.appendingPathComponent("\(sessionId).jsonl")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    /// `<sessionId>/subagents` next to the main transcript.
    public static func subagentsDir(forTranscript url: URL) -> URL {
        url.deletingPathExtension().appendingPathComponent("subagents")
    }

    /// Agent ids that have a meta file, mapped to their meta and transcript URLs.
    public static func listSubagents(in dir: URL) -> [String: (meta: URL, transcript: URL)] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [:] }
        var out: [String: (URL, URL)] = [:]
        for name in names where name.hasPrefix("agent-") && name.hasSuffix(".meta.json") {
            let id = String(name.dropFirst("agent-".count).dropLast(".meta.json".count))
            guard isSafeID(id) else { continue }
            out[id] = (dir.appendingPathComponent(name), dir.appendingPathComponent("agent-\(id).jsonl"))
        }
        return out
    }
}

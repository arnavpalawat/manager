import Foundation

/// Adds/removes the channel's Claude Code hooks in a settings JSON file, leaving everything
/// else in it untouched. Our entries are recognised by their command (`<mgr> hook …`), so
/// install is idempotent and uninstall removes only what install added.
public enum ChannelInstaller {
    public enum Failure: Error, CustomStringConvertible {
        case notJSONObject(String)
        public var description: String {
            switch self { case .notJSONObject(let p): return "\(p) isn't a JSON object; not touching it" }
        }
    }

    public static let editTools = "Edit|Write|MultiEdit|NotebookEdit"

    static func entries(_ exe: String) -> [(event: String, matcher: String, command: String)] {
        let q = shellQuote(exe)
        return [("PreToolUse", editTools, "\(q) hook pre-edit"),
                ("PostToolUse", "*", "\(q) hook post-tool")]
    }

    /// Returns whether the file changed.
    @discardableResult
    public static func apply(install: Bool, executable: String, settings url: URL) throws -> Bool {
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: url), !data.isEmpty {
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Failure.notJSONObject(url.path)
            }
            root = obj
        }
        let before = root
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        for (event, matcher, command) in entries(executable) {
            var groups = hooks[event] as? [[String: Any]] ?? []
            // Remove any previous mgr entry (possibly an older binary path), then re-add.
            groups = groups.compactMap { group in
                var g = group
                let handlers = (g["hooks"] as? [[String: Any]] ?? []).filter { !isOurs($0["command"] as? String) }
                if handlers.isEmpty, (group["hooks"] as? [[String: Any]])?.isEmpty == false { return nil }
                g["hooks"] = handlers
                return g
            }
            if install {
                groups.append(["matcher": matcher,
                               "hooks": [["type": "command", "command": command, "timeout": 10]]])
            }
            hooks[event] = groups.isEmpty ? nil : groups
        }
        root["hooks"] = hooks.isEmpty ? nil : hooks
        guard !NSDictionary(dictionary: root).isEqual(to: before) else { return false }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let out = try JSONSerialization.data(withJSONObject: root,
                                             options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try (out + Data("\n".utf8)).write(to: url, options: .atomic)
        return true
    }

    static func isOurs(_ command: String?) -> Bool {
        guard let c = command else { return false }
        return c.hasSuffix(" hook pre-edit") || c.hasSuffix(" hook post-tool")
            ? (c.contains("/mgr ") || c.contains("/mgr' ")) : false
    }

    static func shellQuote(_ s: String) -> String {
        s.allSatisfy { $0.isLetter || $0.isNumber || "/._-+".contains($0) } ? s
            : "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func isIgnored(_ url: URL, repo: ChannelRepo) -> Bool {
        let r = ProcessRunner.run(ProcessRunner.gitPath, ["check-ignore", "-q", url.path], cwd: repo.toplevel)
        return r?.status == 0
    }
}

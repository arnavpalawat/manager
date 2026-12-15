/// Builds the environment for every spawned terminal.
///
/// Precedence (later wins): inherited process env → user's global env → terminal invariants.
/// `TERM`/`COLORTERM` describe the emulator itself, so user config cannot override them.
public enum EnvBuilder {
    public static let invariants: [String: String] = [
        "TERM": "xterm-256color",
        "COLORTERM": "truecolor",
        "TERM_PROGRAM": "Manager",
    ]

    /// `appendPath` goes at the *end* of PATH, so the app's own tools (e.g. `mgr`) are found
    /// but can never shadow anything the user already has.
    public static func build(base: [String: String], global: [String: String], appendPath: String? = nil) -> [String] {
        var env = base
        for (key, value) in global where isValidKey(key) {
            env[key] = value
        }
        if let dir = appendPath, !dir.isEmpty, !dir.contains(":") {
            let parts = (env["PATH"] ?? "").split(separator: ":").map(String.init)
            if !parts.contains(dir) { env["PATH"] = (parts + [dir]).joined(separator: ":") }
        }
        for (key, value) in invariants {
            env[key] = value
        }
        // Sorted for deterministic output (stable tests, stable child env).
        return env.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
    }

    /// POSIX-ish: non-empty, no '=' and no NUL.
    public static func isValidKey(_ key: String) -> Bool {
        !key.isEmpty && !key.contains("=") && !key.contains("\0")
    }
}

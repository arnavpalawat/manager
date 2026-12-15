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

    public static func build(base: [String: String], global: [String: String]) -> [String] {
        var env = base
        for (key, value) in global where isValidKey(key) {
            env[key] = value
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

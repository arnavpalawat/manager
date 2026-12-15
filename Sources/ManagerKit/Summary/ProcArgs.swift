import Foundation

/// Parses the `KERN_PROCARGS2` sysctl buffer:
/// `[argc: Int32][exec path\0][\0 padding…][argv[0]\0 … argv[argc-1]\0][env…]`.
public enum ProcArgs {
    public static func parse(_ data: Data) -> [String] {
        guard data.count > 4 else { return [] }
        let argc = data.prefix(4).withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard argc > 0, argc < 4096 else { return [] }
        let bytes = [UInt8](data.dropFirst(4))
        var i = 0
        // Skip the exec path, then the NUL padding after it.
        while i < bytes.count && bytes[i] != 0 { i += 1 }
        while i < bytes.count && bytes[i] == 0 { i += 1 }
        var args: [String] = []
        var start = i
        while i < bytes.count && args.count < argc {
            if bytes[i] == 0 {
                args.append(String(decoding: bytes[start..<i], as: UTF8.self))
                start = i + 1
            }
            i += 1
        }
        return args
    }

    /// Re-runnable command for templates: same interpreter trimming as `display`
    /// (`node …/bin/npm run dev` → `npm run dev`), untruncated, shell-quoted where needed.
    public static func shellCommand(_ argv: [String]) -> String {
        guard !argv.isEmpty else { return "" }
        var parts = [(argv[0] as NSString).lastPathComponent] + argv.dropFirst()
        let interpreters: Set<String> = ["node", "python", "python3", "ruby", "bun", "deno"]
        // Only trim when the script looks like an installed command (…/bin/x), not `node server.js`.
        if interpreters.contains(parts[0]), parts.count > 1, parts[1].contains("/bin/") {
            parts = [(parts[1] as NSString).lastPathComponent] + parts.dropFirst(2)
        }
        return parts.map(quote).joined(separator: " ")
    }

    static func quote(_ s: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_./:=@%+,"))
        if !s.isEmpty && s.unicodeScalars.allSatisfy(safe.contains) { return s }
        return "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// Human-friendly command line: argv[0] basename, interpreter noise trimmed, capped length.
    /// `node /x/node_modules/.bin/vite --port 3000` → `vite --port 3000`.
    public static func display(_ argv: [String], maxLength: Int = 80) -> String {
        guard var parts = argv.first.map({ [($0 as NSString).lastPathComponent] + argv.dropFirst() }) else { return "" }
        let interpreters: Set<String> = ["node", "python", "python3", "ruby", "bun", "deno", "bash", "sh", "zsh"]
        if interpreters.contains(parts[0]), parts.count > 1, !parts[1].hasPrefix("-") {
            parts = [(parts[1] as NSString).lastPathComponent] + parts.dropFirst(2)
        }
        let s = parts.joined(separator: " ")
        return s.count > maxLength ? String(s.prefix(maxLength - 1)) + "…" : s
    }
}

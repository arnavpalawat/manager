import Foundation

/// Finds each vendor's own CLI and plans the one-time login that connects an account to it. The
/// app runs the plan in a terminal sheet; nothing here starts a process or touches the network.
public enum VendorCLI {
    /// The three CLIs whose logins the gateway reuses.
    public enum Tool: String, CaseIterable, Sendable {
        case claude, codex, gemini

        /// The executable's file name.
        public var executableName: String { rawValue }

        /// The CLI that logs in an account of `vendor`.
        public init(vendor: Vendor) {
            switch vendor {
            case .claude: self = .claude
            case .openai: self = .codex
            case .gemini: self = .gemini
            }
        }
    }

    /// `codex login` listens on this fixed local port for the browser callback, so only one
    /// Codex login can run at a time; the app must not start a second while one is open.
    public static let codexCallbackPort = 1455

    // MARK: Finding the executable

    /// Every path where `tool` may be installed, most preferred first, without duplicates.
    ///
    /// The app is launched from Finder with launchd's minimal PATH, so the usual install folders
    /// are listed explicitly before the PATH entries, as `HaikuSummarizer.findClaude()` does.
    /// Relative PATH entries are skipped: a GUI app's working directory is arbitrary, and a
    /// relative entry would let whatever folder that is supply the binary.
    /// - Parameter listDirectory: names inside a folder; used for nvm's per-version folders.
    public static func candidates(_ tool: Tool, home: String, path: String,
                                  listDirectory: (String) -> [String] = VendorCLI.directoryNames) -> [String] {
        let homeOK = isSafeAbsolute(home)
        func inHome(_ sub: String) -> String? { homeOK ? (home as NSString).appendingPathComponent(sub) : nil }

        var dirs: [String?] = ["/opt/homebrew/bin", "/usr/local/bin", inHome(".local/bin"), inHome(".npm-global/bin")]
        dirs += path.split(separator: ":").map { String($0) as String? }
        switch tool {
        case .claude:
            dirs.append(inHome(".claude/local"))
        case .codex:
            // The ChatGPT desktop app bundles the Codex CLI but does not put it on PATH.
            let bundled = "Applications/ChatGPT.app/Contents/Resources/codex-cli/bin"
            dirs += ["/" + bundled, inHome(bundled)]
        case .gemini:
            if let nvm = inHome(".nvm/versions/node") {
                dirs += nvmVersions(listDirectory(nvm)).map { (nvm as NSString).appendingPathComponent($0 + "/bin") }
            }
        }

        var seen = Set<String>()
        return dirs.compactMap { $0 }
            .filter(isSafeAbsolute)
            .map { ($0 as NSString).appendingPathComponent(tool.executableName) }
            .filter { seen.insert($0).inserted }
    }

    /// The first candidate that is an executable file, or nil when the CLI is not installed.
    public static func find(_ tool: Tool, home: String = NSHomeDirectory(),
                            path: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
                            isExecutable: (String) -> Bool = VendorCLI.isExecutableFile,
                            listDirectory: (String) -> [String] = VendorCLI.directoryNames) -> String? {
        candidates(tool, home: home, path: path, listDirectory: listDirectory).first(where: isExecutable)
    }

    /// True for an executable regular file (symlinks followed). `FileManager.isExecutableFile`
    /// alone also accepts searchable directories, which would be "found" and then fail to run.
    public static func isExecutableFile(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }

    public static func directoryNames(_ path: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
    }

    /// nvm folder names that look like versions (`v20.11.0`), newest first. Anything else in
    /// the listing is ignored, so a stray or hostile name never becomes part of a path.
    static func nvmVersions(_ names: [String]) -> [String] {
        let parsed: [(name: String, parts: [Int])] = names.compactMap { name in
            let body = name.hasPrefix("v") ? name.dropFirst() : Substring(name)
            let pieces = body.split(separator: ".", omittingEmptySubsequences: false)
            guard !pieces.isEmpty, pieces.count <= 4 else { return nil }
            var parts: [Int] = []
            for p in pieces {
                guard !p.isEmpty, p.count <= 6, p.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(p) else {
                    return nil
                }
                parts.append(n)
            }
            return (name, parts)
        }
        return parsed.sorted { a, b in
            for i in 0..<max(a.parts.count, b.parts.count) {
                let x = i < a.parts.count ? a.parts[i] : 0, y = i < b.parts.count ? b.parts[i] : 0
                if x != y { return x > y }
            }
            return a.name < b.name
        }.map(\.name)
    }

    // MARK: Login plans

    /// One login to run in a terminal: the process, its arguments (without argv[0]) and the
    /// environment changes applied on top of the terminal's own (nil unsets the variable).
    public struct LoginPlan: Equatable, Sendable {
        public var executable: String
        public var arguments: [String]
        public var environment: [String: String?]
        /// One sentence shown to the user above the terminal.
        public var note: String

        public init(executable: String, arguments: [String], environment: [String: String?], note: String) {
            self.executable = executable
            self.arguments = arguments
            self.environment = environment
            self.note = note
        }
    }

    public static let maxProjectIDLength = 100

    /// Google Cloud project ids are lowercase letters, digits and hyphens; older ones may carry
    /// a `domain.com:` prefix. Anything outside that set is refused before it reaches the CLI.
    public static func isValidProjectID(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= maxProjectIDLength else { return false }
        return s.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || ".:-".unicodeScalars.contains($0))
        }
    }

    /// The login that connects `account` to its vendor, or nil when there is nothing to run: an
    /// API-key account (the key is pasted), an executable path that is not absolute or contains
    /// a control character, or a Gemini project id outside the allowed characters.
    ///
    /// Every path in the plan is derived from `paths` and the account's UUID, never from text
    /// the user typed, so a label or project id cannot redirect where a login is written.
    public static func loginPlan(for account: Account, paths: AccountPaths, executable: String) -> LoginPlan? {
        guard account.kind == .subscription, isSafeAbsolute(executable) else { return nil }
        switch account.vendor {
        case .claude:
            // `setup-token` signs in through the browser and prints a one-year subscription token
            // without storing it. Every variable that would point it elsewhere or reuse another
            // login is removed so it talks to Anthropic directly with a clean slate.
            return LoginPlan(
                executable: executable, arguments: ["setup-token"],
                environment: ["ANTHROPIC_API_KEY": nil, "ANTHROPIC_AUTH_TOKEN": nil, "ANTHROPIC_BASE_URL": nil,
                              "CLAUDE_CODE_OAUTH_TOKEN": nil],
                note: "Sign in with the Claude account in your browser; the token it prints is saved for this account.")
        case .openai:
            // A per-account CODEX_HOME keeps each login's auth.json apart, and the file store
            // keeps it out of the shared keychain entry the CLI would otherwise use.
            let home = paths.codexHome(for: account.id).path
            guard isSafeAbsolute(home) else { return nil }
            return LoginPlan(
                executable: executable, arguments: ["login", "-c", "cli_auth_credentials_store=file"],
                environment: ["CODEX_HOME": home],
                note: "Sign in with the ChatGPT account in your browser; only one Codex login can run at a time.")
        case .gemini:
            // The Gemini CLI has no login subcommand. With GOOGLE_GENAI_USE_GCA it asks for
            // consent (press Enter), signs in through the browser, writes .gemini/oauth_creds.json
            // under GEMINI_CLI_HOME and then answers the one prompt. This sequence was derived
            // from reading the CLI source and has not been run end to end.
            let home = paths.geminiHome(for: account.id).path
            guard isSafeAbsolute(home) else { return nil }
            var project: String?
            if let raw = account.projectID, !raw.isEmpty {
                guard isValidProjectID(raw) else { return nil }
                project = raw
            }
            return LoginPlan(
                executable: executable, arguments: ["-p", "Reply with the single word ok"],
                environment: ["GEMINI_CLI_HOME": home, "GOOGLE_GENAI_USE_GCA": "true",
                              "GOOGLE_CLOUD_PROJECT": project,
                              "GEMINI_FORCE_ENCRYPTED_FILE_STORAGE": nil, "GEMINI_FORCE_FILE_STORAGE": nil,
                              "GEMINI_API_KEY": nil, "GOOGLE_API_KEY": nil],
                note: "Press Enter, then sign in with the Google account in your browser.")
        }
    }

    /// The plan as a shell command line, for display only; it is never executed. Unset
    /// variables appear as `env -u`, and every word that is not plainly safe is single-quoted.
    public static func commandLine(_ plan: LoginPlan) -> String {
        let unset = plan.environment.filter { $0.value == nil }.keys.sorted()
        let set = plan.environment.compactMap { k, v in v.map { (k, $0) } }.sorted { $0.0 < $1.0 }
        var words: [String] = []
        if !unset.isEmpty || !set.isEmpty { words.append("env") }
        for k in unset { words += ["-u", shellQuote(k)] }
        for (k, v) in set { words.append(shellQuote(k + "=" + v)) }
        words.append(shellQuote(plan.executable))
        words += plan.arguments.map(shellQuote)
        return words.joined(separator: " ")
    }

    /// POSIX single-quote escaping: a single quote cannot appear inside single quotes, so it is
    /// written as `'\''` (close, escaped quote, reopen).
    public static func shellQuote(_ s: String) -> String {
        if !s.isEmpty, s.unicodeScalars.allSatisfy(shellSafe.contains) { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static let shellSafe = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@%+=:,./_-")

    /// Absolute, and free of the characters that would split or truncate it on the way to exec.
    static func isSafeAbsolute(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.unicodeScalars.contains { $0 == "\0" || $0 == "\n" || $0 == "\r" }
    }
}

/// Picks the subscription token out of what `claude setup-token` printed in the terminal. The
/// text passes through here once and is never logged; anything shown afterwards goes through
/// `redact` first.
public enum SetupTokenCapture {
    static let tokenChars = CharacterSet(charactersIn:
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
    static let prefix = "sk-ant-oat"

    /// A whole run of token characters, so a 250-character run is refused instead of being cut
    /// down to a 200-character "token".
    private static let tokenPattern = try! NSRegularExpression(
        pattern: "(?<![A-Za-z0-9_-])sk-ant-oat[0-9]{2}-[A-Za-z0-9_-]{20,200}(?![A-Za-z0-9_-])")
    private static let exactPattern = try! NSRegularExpression(pattern: "^sk-ant-oat[0-9]{2}-[A-Za-z0-9_-]{20,200}$")
    private static let redactPattern = try! NSRegularExpression(pattern: "sk-ant-oat[A-Za-z0-9_-]*")

    /// The last subscription token in `output`, or nil.
    ///
    /// Escape sequences are removed first. The token is long, so the terminal (or the CLI's own
    /// renderer) may have broken it across lines: a line that reaches the terminal width and
    /// ends inside a token is joined with the next when the joined text is still one valid
    /// token. `columns` is the terminal width when the caller knows it; otherwise the widest
    /// line is taken as the width, which holds for text read back from a terminal's screen.
    public static func token(in output: String, columns: Int? = nil) -> String? {
        let text = unwrap(lines(of: stripEscapes(output)), columns: columns)
        let ns = text as NSString
        guard let last = tokenPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).last else {
            return nil
        }
        return ns.substring(with: last.range)
    }

    /// `text` with every subscription token, or anything starting like one, replaced.
    public static func redact(_ text: String) -> String {
        let ns = text as NSString
        return redactPattern.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length),
                                                      withTemplate: "sk-ant-oat…(redacted)")
    }

    // MARK: Cleaning terminal output

    /// Removes CSI, OSC, DCS and other escape sequences and control characters. Cursor moves
    /// that leave the line become line breaks and moves along it become spaces, so text that
    /// sat apart on screen is never glued into one false token.
    static func stripEscapes(_ s: String) -> String {
        let scalars = Array(s.unicodeScalars)
        var out = String.UnicodeScalarView()
        var i = 0
        func skipString() {  // until BEL, ST (ESC \) or C1 ST
            while i < scalars.count {
                let c = scalars[i].value
                if c == 0x07 || c == 0x9C { i += 1; return }
                if c == 0x1B, i + 1 < scalars.count, scalars[i + 1] == "\\" { i += 2; return }
                i += 1
            }
        }
        func skipCSI() {
            while i < scalars.count, (0x20...0x3F).contains(scalars[i].value) { i += 1 }
            guard i < scalars.count else { return }
            let final = scalars[i]
            i += 1
            switch final {
            case "A", "B", "E", "F", "H", "f", "d": out.append("\n")
            case "C", "G": out.append(" ")
            default: break
            }
        }
        while i < scalars.count {
            let c = scalars[i]
            i += 1
            switch c.value {
            case 0x1B:
                guard i < scalars.count else { break }
                let next = scalars[i]
                i += 1
                switch next {
                case "[": skipCSI()
                case "]", "P", "_", "^", "X": skipString()
                default:
                    // nF sequences (ESC, intermediates 0x20-0x2F, one final byte) and two-byte escapes.
                    if (0x20...0x2F).contains(next.value) {
                        while i < scalars.count, (0x20...0x2F).contains(scalars[i].value) { i += 1 }
                        if i < scalars.count { i += 1 }
                    }
                }
            case 0x9B: skipCSI()
            case 0x9D, 0x90, 0x9E, 0x9F: skipString()
            case 0x0A, 0x0D: out.append(c)
            case 0x09: out.append(" ")
            case 0x00...0x1F, 0x7F...0x9F: break
            default: out.append(c)
            }
        }
        return String(out)
    }

    /// Splits on LF, CRLF and lone CR (a lone CR returns to column 0, so what follows is a
    /// new piece of text, not a continuation), dropping trailing blanks from each line.
    static func lines(of s: String) -> [String] {
        s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                var l = Substring(line)
                while let last = l.last, last == " " { l = l.dropLast() }
                return String(l)
            }
    }

    /// Joins wrapped token lines back together. Without a known width the guess is less
    /// certain, so a continuation line is then also required to hold nothing but the rest of
    /// the token; otherwise a following line such as "Store this token…" could be glued on.
    static func unwrap(_ lines: [String], columns: Int?) -> String {
        let width = columns ?? lines.map(\.count).max() ?? 0
        guard width > 0, var current = lines.first else { return lines.joined(separator: "\n") }
        var physical = current
        var out: [String] = []
        for next in lines.dropFirst() {
            if physical.count == width, let joined = join(current, next, wholeLine: columns == nil) {
                current = joined
            } else {
                out.append(current)
                current = next
            }
            physical = next
        }
        out.append(current)
        return out.joined(separator: "\n")
    }

    /// `line + next` (next without its indent) when `line` ends inside a token that `next`
    /// continues and the joined run is exactly one valid token; otherwise nil.
    private static func join(_ line: String, _ next: String, wholeLine: Bool) -> String? {
        let tail = String(String.UnicodeScalarView(line.unicodeScalars.reversed().prefix { tokenChars.contains($0) }
            .reversed()))
        let rest = String(next.drop { $0 == " " })
        let head = String(String.UnicodeScalarView(rest.unicodeScalars.prefix { tokenChars.contains($0) }))
        guard !tail.isEmpty, !head.isEmpty, !wholeLine || head == rest else { return nil }
        // Both pieces are maximal runs, so `run` is too; the token must begin inside `tail` so
        // the break really falls within it.
        let run = tail + head
        let tailLength = (tail as NSString).length
        var searchEnd = (run as NSString).length
        while true {
            let found = (run as NSString).range(of: prefix, options: .backwards,
                                                range: NSRange(location: 0, length: searchEnd))
            guard found.location != NSNotFound else { return nil }
            searchEnd = found.location
            guard found.location < tailLength else { continue }
            let candidate = (run as NSString).substring(from: found.location)
            let range = NSRange(location: 0, length: (candidate as NSString).length)
            if exactPattern.firstMatch(in: candidate, range: range) != nil { return line + rest }
        }
    }
}

import Foundation

/// What a terminal is doing, as shown in its status bar and on the dashboard.
public struct TermStatus: Equatable, Sendable {
    public enum State: String, Sendable {
        case idle        // at the shell prompt
        case running     // a command is running, nothing notable
        case waiting     // a command is waiting for the user's input
        case serving     // a dev server is up
        case failed      // errors / failed tests
        case succeeded   // passed tests / successful build
        case fullscreen  // vim, htop, claude, … (alternate screen)
    }

    public var state: State
    /// Short description, e.g. "npm run dev · serving :3000".
    public var headline: String
    /// Supporting line from the output (first error, test counts, last line…).
    public var detail: String?
    public var port: Int?

    public init(state: State, headline: String, detail: String? = nil, port: Int? = nil) {
        self.state = state; self.headline = headline; self.detail = detail; self.port = port
    }

    public var needsAttention: Bool { state == .waiting || state == .failed }
}

/// Everything the rules look at. Built by the app from the PTY and the terminal buffer.
public struct TermContext: Sendable {
    /// Foreground command line; nil = shell prompt.
    public var command: String?
    /// The last command that finished (when at the prompt), with its run time.
    public var lastCommand: String?
    public var lastDuration: TimeInterval?
    /// A program is using the alternate screen (vim, htop, less, claude…).
    public var isFullScreen: Bool
    /// Recent screen lines, oldest first, trailing blanks trimmed.
    public var lines: [String]
    /// Port seen earlier for the same running command (servers scroll their URL away).
    public var previousPort: Int?

    public init(command: String?, lastCommand: String? = nil, lastDuration: TimeInterval? = nil,
                isFullScreen: Bool = false, lines: [String], previousPort: Int? = nil) {
        self.command = command; self.lastCommand = lastCommand; self.lastDuration = lastDuration
        self.isFullScreen = isFullScreen; self.lines = lines; self.previousPort = previousPort
    }
}

/// Free, local, table-driven summarizer. Regexes are compiled once; evaluation
/// only runs when a terminal's output settles, over its last few dozen lines.
public enum RuleEngine {
    public static func evaluate(_ ctx: TermContext) -> TermStatus {
        let lines = ctx.lines.map { $0.trimmingCharacters(in: .whitespaces) }
        let lastMeaningful = lines.last { isMeaningful($0) }

        guard let command = ctx.command else {
            return idleStatus(ctx, lines: lines)
        }

        // 1. Waiting for input. A prompt counts only where the cursor is (the last line), so an
        //    answered prompt left on screen above a silent command doesn't. Option menus are the
        //    exception: the question sits above a "❯ 1. …" list, so look a few lines up for those.
        if let prompt = waitingPrompt(in: lines) {
            return TermStatus(state: .waiting, headline: "\(command) · needs input", detail: prompt)
        }

        if ctx.isFullScreen {
            return TermStatus(state: .fullscreen, headline: command, detail: nil, port: ctx.previousPort)
        }

        // 2. Latest signal wins across error / tests / server / success.
        let signal = latestSignal(in: lines)
        let port = signal?.port ?? ctx.previousPort
        switch signal?.kind {
        case .error?:
            return TermStatus(state: .failed, headline: "\(command) · error", detail: signal?.line, port: port)
        case .tests(let passed, let failed)?:
            let summary = testSummary(passed: passed, failed: failed)
            return TermStatus(state: failed > 0 ? .failed : .succeeded, headline: "\(command) · \(summary)",
                              detail: failed > 0 ? firstError(in: lines) : nil, port: port)
        case .success?:
            if let port { return serving(command, port, lastMeaningful) }
            return TermStatus(state: .succeeded, headline: "\(command) · \(signal!.line.prefix(60))", detail: nil)
        case .server?, nil:
            if let port { return serving(command, port, lastMeaningful) }
            return TermStatus(state: .running, headline: "\(command) · running", detail: lastMeaningful)
        }
    }

    // MARK: Pieces

    /// The prompt line if the program is waiting for input, else nil.
    static func waitingPrompt(in lines: [String]) -> String? {
        let nonEmpty = lines.filter { !$0.isEmpty }
        guard let last = nonEmpty.last else { return nil }
        if Rules.waiting.contains(where: { $0.matches(last) }) { return last }
        // Menu: an option line among the last few, with the question (if any) just above it.
        let tail = Array(nonEmpty.suffix(6))
        guard let menuAt = tail.firstIndex(where: { Rules.menuOption.matches($0) }) else { return nil }
        let question = tail[..<menuAt].last { line in Rules.waiting.contains { $0.matches(line) } }
        return question ?? tail[menuAt]
    }

    private static func idleStatus(_ ctx: TermContext, lines: [String]) -> TermStatus {
        guard let last = ctx.lastCommand else {
            return TermStatus(state: .idle, headline: "idle")
        }
        let took = ctx.lastDuration.map { " in " + formatDuration($0) } ?? ""
        // Judge the finished command by the output it left on screen.
        switch latestSignal(in: lines)?.kind {
        case .error?:
            return TermStatus(state: .failed, headline: "\(last) failed\(took)", detail: firstError(in: lines))
        case .tests(let p, let f)?:
            return TermStatus(state: f > 0 ? .failed : .succeeded,
                              headline: "\(last) · \(testSummary(passed: p, failed: f))\(took)",
                              detail: f > 0 ? firstError(in: lines) : nil)
        default:
            return TermStatus(state: .idle, headline: "\(last) finished\(took)")
        }
    }

    private static func serving(_ command: String, _ port: Int, _ last: String?) -> TermStatus {
        TermStatus(state: .serving, headline: "\(command) · serving :\(port)", detail: last, port: port)
    }

    enum SignalKind: Equatable {
        case error
        case tests(passed: Int, failed: Int)
        case server
        case success
    }

    struct Signal {
        let kind: SignalKind
        let line: String
        let index: Int
        var port: Int?
    }

    /// The most recent notable line. A server URL anywhere in the tail is kept as `port`.
    static func latestSignal(in lines: [String]) -> Signal? {
        var latest: Signal?
        var port: Int?
        for (i, line) in lines.enumerated() where !line.isEmpty {
            if let p = Rules.serverPort(in: line) {
                port = p
                latest = Signal(kind: .server, line: line, index: i)
                continue
            }
            if let t = Rules.testCounts(in: line) {
                latest = Signal(kind: .tests(passed: t.passed, failed: t.failed), line: line, index: i)
                continue
            }
            if Rules.errors.contains(where: { $0.matches(line) }) {
                latest = Signal(kind: .error, line: line, index: i)
                continue
            }
            if Rules.success.contains(where: { $0.matches(line) }) {
                latest = Signal(kind: .success, line: line, index: i)
            }
        }
        latest?.port = port
        return latest
    }

    /// First error line, skipping traceback headers (the exception line below them says more).
    static func firstError(in lines: [String]) -> String? {
        lines.first { line in
            !line.hasPrefix("Traceback (most recent call last)") && Rules.errors.contains { $0.matches(line) }
        }.map { String($0.prefix(160)) }
    }

    static func testSummary(passed: Int, failed: Int) -> String {
        failed > 0 ? "\(failed) failed, \(passed) passed" : "\(passed) passed"
    }

    /// Lines worth showing as "what's happening": not blank, not pure punctuation/spinners.
    static func isMeaningful(_ line: String) -> Bool {
        line.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    public static func formatDuration(_ t: TimeInterval) -> String {
        if t < 60 { return String(format: "%.0fs", max(1, t.rounded())) }
        if t < 3600 { return "\(Int(t) / 60)m \(Int(t) % 60)s" }
        return "\(Int(t) / 3600)h \(Int(t) % 3600 / 60)m"
    }
}

/// Precompiled patterns. Add a rule by appending a pattern here (and a fixture test).
enum Rules {
    struct Pattern {
        let re: NSRegularExpression
        init(_ p: String, _ opts: NSRegularExpression.Options = []) {
            re = try! NSRegularExpression(pattern: p, options: opts)
        }
        func matches(_ s: String) -> Bool {
            re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
        }
        func groups(_ s: String) -> [String?]? {
            guard let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
            return (1..<m.numberOfRanges).map { i in
                Range(m.range(at: i), in: s).map { String(s[$0]) }
            }
        }
    }

    static let waiting: [Pattern] = [
        Pattern(#"\[[yY]/[nN]\]|\([yY]/[nN]\)|\[[yY]es/[nN]o\]|\(yes/no(/\[fingerprint\])?\)"#),
        Pattern(#"(?i)password( for [^:]+)?:\s*$|passphrase.*:\s*$"#),
        Pattern(#"(?i)press (any key|enter|return)"#),
        Pattern(#"(?i)(do you want to|would you like to|are you sure|continue\?|proceed\?)"#),
        Pattern(#"^\?\s.+"#),                       // inquirer / npm init style prompts
        Pattern(#"(?i)^enter [^:]{1,40}:\s*$"#),
    ]

    /// Highlighted numbered option (e.g. Claude Code's permission menu).
    static let menuOption = Pattern(#"^[❯›>]\s*\d+\.\s"#)

    static let errors: [Pattern] = [
        Pattern(#"(^|\s)error(\[E\d+\])?:"#, [.caseInsensitive]),   // rustc, swiftc, clang, tsc, generic
        Pattern(#":\d+:\d+: error"#),
        Pattern(#"^npm ERR!|^ERR!|^ERROR\b|^\[ERROR\]|^FATAL\b|^fatal:"#),
        Pattern(#"^Traceback \(most recent call last\)"#),
        Pattern(#"^panic:|^thread '.*' panicked at"#),
        Pattern(#"^Uncaught |^Unhandled |UnhandledPromiseRejection"#),
        Pattern(#"^\w*(Error|Exception): "#),                          // Python / JS exception lines
        Pattern(#"command not found|No such file or directory|Permission denied"#),
        Pattern(#"^BUILD FAILED|^make: \*\*\* "#),
        Pattern(#"✘|✖ "#),
    ]

    static let success: [Pattern] = [
        Pattern(#"^Build complete!|^BUILD SUCCEEDED|^Compiled successfully|compiled successfully"#),
        Pattern(#"^\s*Finished (`?\w+`? )?(profile|release|dev|test)"#),   // cargo
        Pattern(#"(?i)^done in [\d.]+m?s|^✨\s*Done"#),
    ]

    // Servers: a local URL, or "listening on (port) N".
    static let serverURL = Pattern(#"https?://(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1?\]|[\w.-]+\.local):(\d{2,5})"#)
    static let listening = Pattern(#"(?i)listening (?:on|at)(?: port)?:? *(?:[\w.:\[\]]*:)?(\d{2,5})\b"#)

    static func serverPort(in line: String) -> Int? {
        if let g = serverURL.groups(line), let p = g.first.flatMap({ $0 }).flatMap(Int.init) { return p }
        if let g = listening.groups(line), let p = g.first.flatMap({ $0 }).flatMap(Int.init) { return p }
        return nil
    }

    // Test runners → (passed, failed).
    static let jest = Pattern(#"^Tests:\s+(?:(\d+) failed, )?(?:\d+ skipped, )?(?:\d+ todo, )?(\d+) passed"#)
    static let jestAllFailed = Pattern(#"^Tests:\s+(\d+) failed, (\d+) total"#)
    static let vitest = Pattern(#"^Tests\s+(?:(\d+) failed \| )?(\d+) passed"#)
    static let pytest = Pattern(#"^=+ (?:(\d+) failed, )?(\d+) passed"#)
    static let pytestFailedOnly = Pattern(#"^=+ (\d+) failed"#)
    static let cargo = Pattern(#"^test result: \w+\. (\d+) passed; (\d+) failed"#)
    static let xctest = Pattern(#"Executed (\d+) tests?, with (\d+) failures?"#)
    static let goOK = Pattern(#"^ok\s+\S+\s+[\d.]+s"#)
    static let goFail = Pattern(#"^FAIL\s+\S+\s+[\d.]+s"#)

    static func testCounts(in line: String) -> (passed: Int, failed: Int)? {
        func n(_ s: String?) -> Int { s.flatMap(Int.init) ?? 0 }
        if let g = jest.groups(line) { return (n(g[1]), n(g[0])) }
        if let g = jestAllFailed.groups(line) { return (0, n(g[0])) }
        if let g = vitest.groups(line) { return (n(g[1]), n(g[0])) }
        if let g = pytest.groups(line) { return (n(g[1]), n(g[0])) }
        if let g = pytestFailedOnly.groups(line) { return (0, n(g[0])) }
        if let g = cargo.groups(line) { return (n(g[0]), n(g[1])) }
        if let g = xctest.groups(line) { let total = n(g[0]), f = n(g[1]); return (total - f, f) }
        if goOK.matches(line) { return (1, 0) }
        if goFail.matches(line) { return (0, 1) }
        return nil
    }
}

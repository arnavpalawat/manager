import Foundation
import ManagerKit

/// Optional one-line AI summaries from Claude Haiku, via the user's own logged-in `claude`
/// CLI (subscription, not API credits). Off unless `haikuSummaries` is true in config.json.
///
/// Cost control: only terminals whose rule status changed are summarized; changes are
/// debounced; each terminal is summarized at most once per `minInterval`; one call at a
/// time, batching every eligible terminal; failures back off. Output is redacted first.
final class HaikuSummarizer {
    var enabled = false {
        didSet { if !enabled { dirty.removeAll() } }
    }
    /// Path of the `claude` executable; resolved on first use (tests may set a fake).
    var executable: String?
    var minInterval: TimeInterval = 60
    var debounce: TimeInterval = 3
    var timeout: TimeInterval = 60
    var failureBackoff: TimeInterval = 300

    /// Supplies live terminals by id (the tiles controller).
    var terminals: () -> [TermPane] = { [] }

    private let workDir: URL
    private var dirty: Set<PaneID> = []
    private var lastSent: [PaneID: Date] = [:]
    private var inFlight = false
    private var flushScheduled = false
    private var backoffUntil: Date?
    private(set) var calls = 0
    private(set) var lastError: String?

    init(store: JSONStore) {
        workDir = store.directory.appendingPathComponent("haiku-cwd", isDirectory: true)
    }

    /// A terminal's rule-based status changed.
    func statusChanged(_ pane: TermPane) {
        guard enabled, !pane.aiMuted else { return }
        dirty.insert(pane.paneID)
        scheduleFlush(after: debounce)
    }

    func forget(_ id: PaneID) {
        dirty.remove(id)
        lastSent[id] = nil
    }

    private func scheduleFlush(after delay: TimeInterval) {
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, delay)) { [weak self] in
            self?.flushScheduled = false
            self?.flush()
        }
    }

    private func flush() {
        guard enabled, !inFlight, !dirty.isEmpty else { return }
        let now = Date()
        if let until = backoffUntil, now < until { return scheduleFlush(after: until.timeIntervalSince(now)) }
        guard let exe = executable ?? Self.findClaude() else {
            lastError = "claude CLI not found"
            dirty.removeAll()
            return
        }
        executable = exe

        let live = Dictionary(terminals().map { ($0.paneID, $0) }, uniquingKeysWith: { a, _ in a })
        dirty = dirty.filter { live[$0] != nil && !(live[$0]!.aiMuted) }
        let ready = dirty.filter { now.timeIntervalSince(lastSent[$0] ?? .distantPast) >= minInterval }
        if ready.isEmpty {
            let next = dirty.compactMap { lastSent[$0] }.map { $0.addingTimeInterval(minInterval) }.min() ?? now
            return scheduleFlush(after: next.timeIntervalSince(now))
        }

        var items: [HaikuBatch.Item] = []
        var byNumber: [Int: (id: PaneID, job: pid_t?)] = [:]
        for (n, id) in ready.sorted(by: { $0.uuidString < $1.uuidString }).enumerated() {
            guard let t = live[id] else { continue }
            let number = n + 1
            items.append(.init(id: number, command: t.foreground?.command, status: t.status.headline,
                               lines: t.summaryLines()))
            byNumber[number] = (id, t.foreground?.pgid)
            lastSent[id] = now
            dirty.remove(id)
        }
        guard !items.isEmpty else { return }

        inFlight = true
        calls += 1
        let prompt = HaikuBatch.prompt(items)
        let ids = Set(byNumber.keys)
        let (dir, limit) = (workDir, timeout)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Self.run(exe, prompt: prompt, cwd: dir, timeout: limit)
            DispatchQueue.main.async {
                guard let self else { return }
                self.inFlight = false
                switch result {
                case .success(let text):
                    self.lastError = nil
                    let parsed = HaikuBatch.parse(text, ids: ids)
                    let panes = Dictionary(self.terminals().map { ($0.paneID, $0) }, uniquingKeysWith: { a, _ in a })
                    for (n, summary) in parsed {
                        guard let target = byNumber[n], let pane = panes[target.id] else { continue }
                        pane.setAISummary(summary, forJob: target.job)
                    }
                case .failure(let message):
                    self.lastError = message
                    self.backoffUntil = Date().addingTimeInterval(self.failureBackoff)
                }
                if !self.dirty.isEmpty { self.scheduleFlush(after: self.debounce) }
            }
        }
    }

    // MARK: Process

    enum RunResult { case success(String), failure(String) }

    /// Run `claude -p …` with the prompt on stdin, from an empty folder (so no project hooks,
    /// MCP config or CLAUDE.md load), with API keys stripped (so the subscription is used).
    static func run(_ exe: String, prompt: String, cwd: URL, timeout: TimeInterval) -> RunResult {
        try? FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = HaikuBatch.arguments()
        p.currentDirectoryURL = cwd
        var env = HaikuBatch.environment(from: ProcessInfo.processInfo.environment)
        // Finder-launched apps have a minimal PATH; the CLI may need node next to it.
        let dir = (exe as NSString).deletingLastPathComponent
        env["PATH"] = [dir, "/opt/homebrew/bin", "/usr/local/bin", env["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
        p.environment = env
        let out = Pipe(), input = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = input
        do { try p.run() } catch { return .failure("could not launch claude: \(error.localizedDescription)") }
        let watchdog = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        DispatchQueue.global(qos: .utility).async {
            input.fileHandleForWriting.write(Data(prompt.utf8))
            try? input.fileHandleForWriting.close()
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        watchdog.cancel()
        guard p.terminationStatus == 0, let text = HaikuBatch.resultText(fromJSON: data) else {
            return .failure("claude exited \(p.terminationStatus) (logged out, offline, or rate-limited?)")
        }
        return .success(text)
    }

    static func findClaude() -> String? {
        let home = NSHomeDirectory()
        let pathDirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let candidates = ["/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin", home + "/.claude/local",
                          home + "/.npm-global/bin"] + pathDirs
        return candidates.lazy.map { ($0 as NSString).appendingPathComponent("claude") }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

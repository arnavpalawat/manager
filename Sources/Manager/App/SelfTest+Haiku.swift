import AppKit
import ManagerKit

/// Self-test for optional Haiku summaries, using a fake `claude` that records how it was called.
extension SelfTest {
    static func haikuChecks(_ tiles: TilesViewController) async {
        guard let haiku = tiles.haiku else { return check("haiku summarizer installed", false) }
        check("AI summaries are off by default", !haiku.enabled)

        let dir = NSTemporaryDirectory() + "selftest-fakeclaude-\(getpid())"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let script = dir + "/claude"
        let body = #"""
        #!/bin/sh
        d="$(dirname "$0")"
        printf '%s\n' "$@" > "$d/args.txt"
        env > "$d/env.txt"
        pwd > "$d/cwd.txt"
        cat > "$d/stdin.txt"
        echo call >> "$d/calls.txt"
        res=""
        for i in $(grep -o '### Terminal [0-9]*' "$d/stdin.txt" | awk '{print $3}'); do res="$res$i: fake summary $i\\n"; done
        printf '{"type":"result","is_error":false,"result":"%s"}' "$res"
        """#
        try? body.write(toFile: script, atomically: true, encoding: .utf8)
        chmod(script, 0o755)
        func read(_ f: String) -> String { (try? String(contentsOfFile: dir + "/" + f, encoding: .utf8)) ?? "" }
        func calls() -> Int { read("calls.txt").split(separator: "\n").count }

        setenv("ANTHROPIC_API_KEY", "selftest-must-not-leak", 1)
        defer {
            unsetenv("ANTHROPIC_API_KEY")
            haiku.enabled = false
            try? FileManager.default.removeItem(atPath: dir)
        }
        haiku.executable = script
        haiku.debounce = 2      // both terminals settle within this window → one batch
        haiku.minInterval = 30  // longer than the checks, so no second call sneaks in
        haiku.enabled = true

        let terms = Array(tiles.panes.values.compactMap { $0 as? TermPane }.prefix(2))
        guard terms.count == 2 else { return check("two terminals for batching", false) }
        // Both change status at nearly the same time → one batched call.
        // Jobs outlive the checks: a job change (correctly) clears the AI line.
        terms[0].terminalView.send(txt: #"sh -c 'echo "API_TOKEN=supersecret123"; echo "error: boom"; sleep 20'"# + "\n")
        terms[1].terminalView.send(txt: "sleep 20\n")
        await waitFor(12) { terms.allSatisfy { $0.aiSummary != nil } }
        check("AI summary shown for both terminals", terms.allSatisfy { $0.aiSummary?.hasPrefix("fake summary") == true })
        check("two terminals → one batched call", calls() == 1)
        check("status bar shows the AI line", terms[0].statusBar.summaryText.contains("✦ fake summary"))
        check("secrets are redacted before sending", !read("stdin.txt").contains("supersecret123") && read("stdin.txt").contains("API_TOKEN=[redacted]"))
        check("API key stripped so the subscription is used", !read("env.txt").contains("ANTHROPIC_API_KEY"))
        let args = read("args.txt").split(separator: "\n").map(String.init)
        check("called as claude -p --model haiku, no tools, no --bare",
              args.first == "-p" && args.contains("haiku") && args.contains("--no-session-persistence") && !args.contains("--bare"))
        check("runs from an empty folder (no project hooks/CLAUDE.md)", read("cwd.txt").contains("haiku-cwd"))

        // Rate limit: a quick second change doesn't call again before minInterval.
        let before = calls()
        terms.forEach { $0.terminalView.send(txt: "\u{3}") } // Ctrl-C both jobs → status changes
        await step(3.0)
        check("per-terminal rate limit holds", calls() == before)

        // Mute and disable.
        terms[0].aiMuted = true
        check("muting clears that terminal's AI line", terms[0].aiSummary == nil)
        terms[0].aiMuted = false
        haiku.enabled = false
        let off = calls()
        terms[0].terminalView.send(txt: "sleep 1\n")
        await step(3.0)
        check("disabled: no calls", calls() == off)
    }
}

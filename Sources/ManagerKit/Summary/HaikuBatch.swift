import Foundation

/// Removes obvious secrets before terminal output leaves the machine.
/// Best-effort: it catches common token shapes and `key=value` secrets, not everything.
public enum SecretRedactor {
    static let patterns: [NSRegularExpression] = [
        #"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"#,
        #"\b(?:sk|pk|rk)-[A-Za-z0-9_\-]{16,}"#,                         // OpenAI/Anthropic/Stripe-style keys
        #"\bgh[pousr]_[A-Za-z0-9]{20,}"#,                                // GitHub tokens
        #"\bxox[abprs]-[A-Za-z0-9\-]{10,}"#,                             // Slack
        #"\bAKIA[0-9A-Z]{16}\b"#,                                        // AWS access key id
        #"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"#, // JWT
        #"(?i)\bbearer\s+[A-Za-z0-9._\-~+/]{12,}=*"#,
        #"(?i)\b([A-Z0-9_]*(?:api[_-]?key|token|secret|passw(?:or)?d|credential)[A-Z0-9_]*)\s*([=:])\s*\S+"#,
        #"://[^/\s:@]+:[^@\s/]+@"#,                                      // user:pass@ in URLs
        #"\b[A-Fa-f0-9]{40,}\b"#,                                        // long hex secrets
    ].map { try! NSRegularExpression(pattern: $0) }

    public static func redact(_ text: String) -> String {
        var s = text
        for (i, re) in patterns.enumerated() {
            let range = NSRange(s.startIndex..., in: s)
            let template: String
            switch i {
            case 7: template = "$1$2[redacted]"   // keep the variable name, drop the value
            case 8: template = "://[redacted]@"
            default: template = "[redacted]"
            }
            s = re.stringByReplacingMatches(in: s, range: range, withTemplate: template)
        }
        return s
    }
}

/// One batched `claude -p --model haiku` request covering several terminals.
public enum HaikuBatch {
    public struct Item: Equatable, Sendable {
        public let id: Int
        public let command: String?
        public let status: String
        public let lines: [String]
        public init(id: Int, command: String?, status: String, lines: [String]) {
            self.id = id; self.command = command; self.status = status; self.lines = lines
        }
    }

    public static let systemPrompt = """
    You summarize what developer terminals are doing. For each terminal you get its \
    foreground command, a rule-based status and its recent output. Reply with exactly one \
    line per terminal, formatted "<id>: <summary>", where the summary is at most 12 words, \
    plain text, present tense, and says what is happening or what needs attention. \
    No other text.
    """

    /// Lines per terminal sent to the model (bounded cost).
    public static let maxLines = 40

    public static func prompt(_ items: [Item]) -> String {
        items.map { item in
            let body = item.lines.suffix(maxLines).map(SecretRedactor.redact).joined(separator: "\n")
            return """
            ### Terminal \(item.id)
            command: \(item.command.map(SecretRedactor.redact) ?? "(shell prompt)")
            status: \(SecretRedactor.redact(item.status))
            output:
            \(body)
            """
        }.joined(separator: "\n\n")
    }

    /// Parse "<id>: <summary>" lines from the model's text. Unknown ids and junk are ignored.
    public static func parse(_ text: String, ids: Set<Int>) -> [Int: String] {
        var out: [Int: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "-*• "))
            guard let colon = line.firstIndex(of: ":"),
                  let id = Int(line[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: " #Terminal")))
                    ?? Int(line[..<colon].filter(\.isNumber)),
                  ids.contains(id) else { continue }
            let summary = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !summary.isEmpty { out[id] = String(summary.prefix(140)) }
        }
        return out
    }

    /// Extract `result` from `--output-format json`; nil on error results.
    public static func resultText(fromJSON data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["is_error"] as? Bool) != true,
              let result = obj["result"] as? String else { return nil }
        return result
    }

    /// Arguments for a cheap, isolated, tool-less print-mode call.
    /// No `--bare`: per the Claude Code docs it skips subscription login.
    public static func arguments() -> [String] {
        ["-p", "--model", "haiku", "--tools", "",
         "--no-session-persistence",
         "--system-prompt", systemPrompt,
         "--strict-mcp-config", "--mcp-config", #"{"mcpServers":{}}"#,
         "--disable-slash-commands",
         "--output-format", "json"]
    }

    /// The child's environment: API credentials removed so the user's subscription login
    /// is used (in print mode an API key would always take precedence and bill the API).
    public static func environment(from base: [String: String]) -> [String: String] {
        var env = base
        for key in ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"] { env[key] = nil }
        return env
    }
}

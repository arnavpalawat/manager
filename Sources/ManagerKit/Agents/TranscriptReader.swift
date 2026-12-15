import Foundation

/// On-demand reads of a transcript's tail (for the detail pane). Never called on a timer.
public enum TranscriptReader {
    public struct Entry: Equatable, Sendable {
        public enum Role: String, Sendable { case user, assistant }
        public var role: Role
        public var text: String
    }

    /// Condensed entries from the last `maxBytes` of the file, oldest first.
    public static func tail(of url: URL, maxBytes: Int = 512 << 10, limit: Int = 60) -> [Entry] {
        guard let data = readTail(url, maxBytes: maxBytes) else { return [] }
        return Array(parse(data).suffix(limit))
    }

    /// What the agent reported back: its last `SubagentHandback` message if it used one,
    /// otherwise its last assistant text.
    public static func finalReport(of url: URL, maxBytes: Int = 1 << 20) -> String? {
        guard let data = readTail(url, maxBytes: maxBytes) else { return nil }
        if let handback = lastHandback(in: data) { return handback }
        return parse(data, toolSummaries: false).last { $0.role == .assistant }?.text
    }

    static func lastHandback(in data: Data) -> String? {
        let marker = Data("SubagentHandback".utf8)
        for line in data.split(separator: 0x0A).reversed() where line.range(of: marker) != nil {
            guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let blocks = (obj["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
            for b in blocks.reversed() where b["type"] as? String == "tool_use" && b["name"] as? String == "SubagentHandback" {
                if let msg = (b["input"] as? [String: Any])?["message"] as? String, !msg.isEmpty { return msg }
            }
        }
        return nil
    }

    static func readTail(_ url: URL, maxBytes: Int) -> Data? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let size = try? h.seekToEnd() else { return nil }
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        guard (try? h.seek(toOffset: start)) != nil, var data = try? h.readToEnd() else { return nil }
        if start > 0, let nl = data.firstIndex(of: 0x0A) { data = data[data.index(after: nl)...] } // drop partial first line
        return data
    }

    static func parse(_ data: Data, toolSummaries: Bool = true) -> [Entry] {
        var out: [Entry] = []
        for line in data.split(separator: 0x0A) {
            guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let type = obj["type"] as? String, let role = Entry.Role(rawValue: type),
                  let message = obj["message"] as? [String: Any] else { continue }
            var parts: [String] = []
            if let s = message["content"] as? String {
                parts.append(s)
            } else if let blocks = message["content"] as? [[String: Any]] {
                for b in blocks {
                    switch b["type"] as? String {
                    case "text": if let t = b["text"] as? String { parts.append(t) }
                    case "tool_use" where toolSummaries: parts.append("→ \(b["name"] as? String ?? "tool")")
                    case "tool_result" where toolSummaries: parts.append((b["is_error"] as? Bool) == true ? "← error" : "← result")
                    default: break
                    }
                }
            }
            let text = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { out.append(Entry(role: role, text: text)) }
        }
        return out
    }
}

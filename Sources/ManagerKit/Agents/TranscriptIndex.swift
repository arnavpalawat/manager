import Foundation

/// Who wrote a transcript line: the orchestrator (main session) or a subagent.
public enum TranscriptOwner: Hashable, Sendable {
    case orchestrator
    case agent(String)
}

/// How a tool call (here: an Agent call) was reported finished in its parent's transcript.
public struct ToolCompletion: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// Foreground call: the `tool_result` itself is the end.
        case result(isError: Bool)
        /// Background call: a `<task-notification>` arrives later.
        /// `result` is the notification's `<result>` text, truncated; it may only point at a handback.
        case notification(status: String, summary: String?, result: String?)
    }
    public var kind: Kind
    public var at: Date?
}

/// Incrementally indexes Claude transcripts (JSON lines).
///
/// Each file is read from where the last pass stopped; only complete lines are consumed,
/// so a line being written concurrently is picked up whole on the next pass.
/// Holds ids, flags and timestamps only — never message bodies.
/// Not thread-safe: own it from a single queue.
public final class TranscriptIndex {
    /// tool_use id → every transcript containing that call. Usually one, but fork agents
    /// copy their parent's history, so the parent's calls also appear in the fork's file.
    public private(set) var toolUseOwners: [String: Set<TranscriptOwner>] = [:]
    /// tool_use id → when it was issued (earliest sighting). For Agent calls this is the
    /// agent's true start: a fork's own first line is copied history, not its start.
    public private(set) var toolUseAt: [String: Date] = [:]
    /// tool_use id → completion, per transcript it was seen in. Only the copy in the *spawner's*
    /// transcript is meaningful: a fork's own file holds a placeholder result for its spawning call.
    /// Within one transcript a notification overrides a plain result.
    public private(set) var completions: [String: [TranscriptOwner: ToolCompletion]] = [:]

    public func completion(for toolUseId: String, in owner: TranscriptOwner) -> ToolCompletion? {
        completions[toolUseId]?[owner]
    }
    /// First timestamp seen in each subagent's own transcript (fallback start time).
    public private(set) var firstTimestamp: [String: Date] = [:]

    private var offsets: [URL: UInt64] = [:]
    private let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public init() {}

    /// Read new complete lines of `url`. Missing files are ignored (they may not exist yet).
    public func ingest(fileAt url: URL, owner: TranscriptOwner, chunkSize: Int = 4 << 20) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        var offset = offsets[url] ?? 0
        if size < offset { offset = 0 } // file was replaced/truncated: start over
        guard size > offset, (try? handle.seek(toOffset: offset)) != nil else { return }

        var pending = Data()
        while let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty {
            pending.append(chunk)
            let used = ingest(data: pending, owner: owner)
            offset += UInt64(used)
            pending.removeFirst(used)
        }
        offsets[url] = offset
    }

    /// Process every complete line in `data`; returns the number of bytes consumed.
    @discardableResult
    public func ingest(data: Data, owner: TranscriptOwner) -> Int {
        var consumed = 0
        var start = data.startIndex
        while let nl = data[start...].firstIndex(of: 0x0A) {
            ingestLine(data[start..<nl], owner: owner)
            start = data.index(after: nl)
            consumed = data.distance(from: data.startIndex, to: start)
        }
        return consumed
    }

    // MARK: Line parsing

    private static let markers: [Data] = ["\"tool_use\"", "\"tool_result\"", "task-notification"].map { Data($0.utf8) }

    private func ingestLine(_ line: Data, owner: TranscriptOwner) {
        let needsStart: Bool
        if case .agent(let id) = owner, firstTimestamp[id] == nil { needsStart = true } else { needsStart = false }
        // Cheap pre-filter: most lines (plain text, attachments) are irrelevant and can be large.
        guard needsStart || Self.markers.contains(where: { line.range(of: $0) != nil }) else { return }
        guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        let at = (obj["timestamp"] as? String).flatMap { iso.date(from: $0) }

        if needsStart, case .agent(let id) = owner, let at { firstTimestamp[id] = at }

        // Only real conversation lines; log records (api-request-blob, …) repeat content without timestamps.
        let isMessage = ["user", "assistant"].contains(obj["type"] as? String ?? "")
        if isMessage, let message = obj["message"] as? [String: Any], let blocks = message["content"] as? [[String: Any]] {
            let isAsyncLaunch = ((obj["toolUseResult"] as? [String: Any])?["isAsync"] as? Bool) == true
            for block in blocks {
                switch block["type"] as? String {
                case "tool_use":
                    guard let id = block["id"] as? String else { continue }
                    toolUseOwners[id, default: []].insert(owner)
                    if let at, at < (toolUseAt[id] ?? .distantFuture) { toolUseAt[id] = at }
                case "tool_result":
                    // A background launch acknowledgement is not the end of the agent.
                    guard !isAsyncLaunch, let id = block["tool_use_id"] as? String else { continue }
                    let prev = completions[id]?[owner]
                    if case .notification? = prev?.kind { continue }
                    let when = [at, prev?.at].compactMap { $0 }.min()
                    completions[id, default: [:]][owner] = ToolCompletion(
                        kind: .result(isError: (block["is_error"] as? Bool) == true), at: when)
                default:
                    break
                }
            }
        }

        if line.range(of: Self.markers[2]) != nil {
            Self.forEachString(in: obj, depth: 0) { s in
                guard s.contains("<task-notification>"),
                      let id = Self.tag("tool-use-id", in: s),
                      let status = Self.tag("status", in: s) else { return }
                // The same notification is logged several times, some copies without a timestamp:
                // keep the earliest known time.
                let prev = completions[id]?[owner]
                let prevAt = { if case .notification = prev?.kind { return prev?.at } else { return nil } }()
                let when = [at, prevAt].compactMap { $0 }.min()
                let result = Self.tag("result", in: s).map { String($0.prefix(Self.maxResultChars)) }
                completions[id, default: [:]][owner] = ToolCompletion(
                    kind: .notification(status: status, summary: Self.tag("summary", in: s), result: result), at: when)
            }
        }
    }

    static let maxResultChars = 16_000

    private static func forEachString(in value: Any, depth: Int, _ body: (String) -> Void) {
        guard depth < 8 else { return }
        switch value {
        case let s as String: body(s)
        case let d as [String: Any]: d.values.forEach { forEachString(in: $0, depth: depth + 1, body) }
        case let a as [Any]: a.forEach { forEachString(in: $0, depth: depth + 1, body) }
        default: break
        }
    }

    static func tag(_ name: String, in s: String) -> String? {
        guard let open = s.range(of: "<\(name)>"),
              let close = s.range(of: "</\(name)>", range: open.upperBound..<s.endIndex) else { return nil }
        return String(s[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

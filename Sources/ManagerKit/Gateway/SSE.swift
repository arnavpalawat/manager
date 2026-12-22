import Foundation

/// Incremental Server-Sent Events parser. Bytes go in as they arrive from the network, in
/// chunks of any size; complete events come out. Works on bytes so a UTF-8 character split
/// across two chunks is never decoded in halves.
public struct SSEParser: Sendable {
    /// A single event larger than this is dropped; no vendor sends anything close.
    public static let maxEventBytes = 8 << 20

    private var buffer = Data()
    private var event: String?
    private var data: [String] = []
    private var size = 0

    public init() {}

    public mutating func feed(_ chunk: Data) -> [SSEEvent] {
        buffer.append(chunk)
        var out: [SSEEvent] = []
        var start = buffer.startIndex
        var i = start
        while i < buffer.endIndex {
            let byte = buffer[i]
            guard byte == 0x0A || byte == 0x0D else { i += 1; continue }
            // A CR at the very end may be the first half of CRLF; wait for the next chunk.
            if byte == 0x0D && i + 1 == buffer.endIndex { break }
            let line = buffer[start..<i]
            i += (byte == 0x0D && buffer[i + 1] == 0x0A) ? 2 : 1
            start = i
            if let done = take(line) { out.append(done) }
        }
        buffer = Data(buffer[start...])
        if buffer.count > Self.maxEventBytes { reset() }
        return out
    }

    /// Call when the stream ends: an event not yet terminated by a blank line is discarded, as
    /// the SSE specification requires.
    public mutating func reset() {
        buffer = Data()
        event = nil
        data = []
        size = 0
    }

    private mutating func take(_ line: Data) -> SSEEvent? {
        if line.isEmpty {
            defer { event = nil; data = []; size = 0 }
            guard !data.isEmpty, size <= Self.maxEventBytes else { return nil }
            return SSEEvent(event: event, data: data.joined(separator: "\n"))
        }
        size += line.count
        guard size <= Self.maxEventBytes, line.first != 0x3A else { return nil }  // ":" starts a comment
        let text = String(decoding: line, as: UTF8.self)
        let field: Substring, value: Substring
        if let colon = text.firstIndex(of: ":") {
            field = text[..<colon]
            let rest = text[text.index(after: colon)...]
            value = rest.first == " " ? rest.dropFirst() : rest
        } else {
            field = Substring(text)
            value = ""
        }
        switch field {
        case "event": event = String(value)
        case "data": data.append(String(value))
        default: break  // "id" and "retry" are not used by any vendor here
        }
        return nil
    }
}

extension SSEEvent {
    /// The event as bytes on the wire, including the blank line that ends it.
    public var encoded: Data {
        var s = ""
        if let event, !event.isEmpty {
            s += "event: " + event.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ") + "\n"
        }
        for line in data.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false) {
            s += "data: " + line + "\n"
        }
        s += "\n"
        return Data(s.utf8)
    }
}

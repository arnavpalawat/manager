import Foundation

// The gateway's own HTTP/1.1 framing. Claude Code is the only intended client, but the socket
// is reachable by any local process, so the parser is strict: anything ambiguous about where a
// request ends (the root of request smuggling) is rejected rather than guessed at.

// MARK: Requests

public enum HTTPVersion: String, Equatable, Sendable {
    case http10 = "HTTP/1.0"
    case http11 = "HTTP/1.1"
}

/// Why a request could not be parsed. Messages are fixed strings from this file and never echo
/// the client's bytes, so they are safe to send back and cannot leak a header such as a key.
public enum HTTPWireError: Error, Equatable, Sendable {
    case malformed(String)
    case targetTooLong
    case headTooLarge
    case bodyTooLarge
    case notImplemented(String)
    case versionNotSupported

    public var status: Int {
        switch self {
        case .malformed: return 400
        case .targetTooLong: return 414
        case .headTooLarge: return 431
        case .bodyTooLarge: return 413
        case .notImplemented: return 501
        case .versionNotSupported: return 505
        }
    }

    public var message: String {
        switch self {
        case .malformed(let m), .notImplemented(let m): return m
        case .targetTooLong: return "request target too long"
        case .headTooLarge: return "request head too large"
        case .bodyTooLarge: return "request body too large"
        case .versionNotSupported: return "HTTP version not supported"
        }
    }
}

/// The request line and headers, available before the body has arrived so the server can turn
/// away an unauthenticated request without reading its body, and answer `Expect: 100-continue`.
public struct HTTPRequestHead: Equatable, Sendable {
    public var method: String
    /// Origin-form target as sent: path plus optional `?query`.
    public var target: String
    public var version: HTTPVersion
    public var headers: HTTPHeaders

    public init(method: String, target: String, version: HTTPVersion = .http11, headers: HTTPHeaders = HTTPHeaders()) {
        self.method = method
        self.target = target
        self.version = version
        self.headers = headers
    }

    /// HTTP/1.0 connections are never kept alive; HTTP/1.1 ones are unless the client says
    /// `Connection: close`.
    public var wantsClose: Bool {
        if version == .http10 { return true }
        return headers.values("connection").contains { list in
            list.split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces).lowercased() == "close" }
        }
    }

    public var expectsContinue: Bool {
        version == .http11
            && headers.values("expect").contains {
                $0.trimmingCharacters(in: .whitespaces).lowercased() == "100-continue"
            }
    }
}

public struct HTTPRequest: Equatable, Sendable {
    public var head: HTTPRequestHead
    public var body: Data

    public init(head: HTTPRequestHead, body: Data = Data()) {
        self.head = head
        self.body = body
    }

    public var method: String { head.method }
    public var target: String { head.target }
    public var version: HTTPVersion { head.version }
    public var headers: HTTPHeaders { head.headers }
}

/// Incremental HTTP/1.1 request parser. Bytes go in as they arrive, in chunks of any size;
/// complete requests come out one at a time, and bytes of a pipelined next request stay
/// buffered. After an error the parser stays failed: the connection is not salvageable once
/// its framing is in doubt.
public struct HTTPRequestParser: Sendable {
    public static let methods: Set<String> = ["GET", "HEAD", "POST", "PUT", "DELETE", "PATCH", "OPTIONS"]
    public static let maxTargetBytes = 8 * 1024
    public static let maxHeadBytes = 64 * 1024
    public static let maxHeaderFields = 200
    public static let maxBodyBytes = 64 * 1024 * 1024
    /// A chunk-size line is a hex number and an optional extension; nothing legitimate is long.
    static let maxChunkLineBytes = 4 * 1024

    private enum State: Sendable {
        case head
        case fixed(HTTPRequestHead, remaining: Int)
        case chunkSize(HTTPRequestHead)
        case chunkData(HTTPRequestHead, remaining: Int)
        case chunkDataEnd(HTTPRequestHead)
        case trailers(HTTPRequestHead, bytes: Int)
        case failed(HTTPWireError)
    }

    private var buffer: [UInt8] = []
    private var start = 0
    /// How far into the unread bytes the search for the end of the head has already looked, so
    /// a head fed one byte at a time is scanned once rather than once per byte.
    private var headScanned = 0
    private var state: State = .head
    private var body = Data()

    /// True once any byte of the next request has arrived, including stray blank lines before
    /// it. The server uses it to start the timeout for a request head that never completes.
    public private(set) var hasPartialRequest = false

    public init() {}

    /// The head of the request whose body is still arriving, or nil.
    public var head: HTTPRequestHead? {
        switch state {
        case .fixed(let h, _), .chunkSize(let h), .chunkData(let h, _), .chunkDataEnd(let h), .trailers(let h, _):
            return h
        case .head, .failed:
            return nil
        }
    }

    /// Bytes received but not yet consumed, such as a pipelined request waiting its turn.
    public var bufferedByteCount: Int { buffer.count - start }

    public mutating func feed(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        if case .failed = state { return }
        if case .head = state { hasPartialRequest = true }
        buffer.append(contentsOf: chunk)
    }

    /// The next complete request, nil when more bytes are needed.
    public mutating func next() throws -> HTTPRequest? {
        if case .failed(let e) = state { throw e }
        do {
            let request = try advance()
            compact()
            return request
        } catch let e as HTTPWireError {
            state = .failed(e)
            buffer = []
            start = 0
            body = Data()
            throw e
        }
    }

    // MARK: State machine

    private mutating func advance() throws -> HTTPRequest? {
        while true {
            switch state {
            case .failed(let e):
                throw e
            case .head:
                guard let h = try parseHead() else { return nil }
                if let done = try beginBody(h) { return done }
            case .fixed(let h, let remaining):
                let n = min(remaining, bufferedByteCount)
                body.append(contentsOf: buffer[start..<start + n])
                start += n
                if remaining - n > 0 {
                    state = .fixed(h, remaining: remaining - n)
                    return nil
                }
                return finish(h)
            case .chunkSize(let h):
                let tooLong = HTTPWireError.malformed("chunk size line too long")
                guard let line = try takeLine(limit: Self.maxChunkLineBytes, overflow: tooLong) else { return nil }
                let size = try Self.chunkSize(line)
                if size == 0 {
                    state = .trailers(h, bytes: 0)
                } else {
                    guard size <= Self.maxBodyBytes - body.count else { throw HTTPWireError.bodyTooLarge }
                    state = .chunkData(h, remaining: size)
                }
            case .chunkData(let h, let remaining):
                let n = min(remaining, bufferedByteCount)
                body.append(contentsOf: buffer[start..<start + n])
                start += n
                if remaining - n > 0 {
                    state = .chunkData(h, remaining: remaining - n)
                    return nil
                }
                state = .chunkDataEnd(h)
            case .chunkDataEnd(let h):
                guard bufferedByteCount >= 2 else { return nil }
                guard buffer[start] == 0x0D, buffer[start + 1] == 0x0A else {
                    throw HTTPWireError.malformed("chunk data not followed by CRLF")
                }
                start += 2
                state = .chunkSize(h)
            case .trailers(let h, let bytes):
                guard let line = try takeLine(limit: Self.maxHeadBytes - bytes, overflow: .headTooLarge) else {
                    return nil
                }
                // Trailers are read only to find the end of the message; none are honoured.
                if line.isEmpty { return finish(h) }
                let total = bytes + line.count + 2
                guard total <= Self.maxHeadBytes else { throw HTTPWireError.headTooLarge }
                state = .trailers(h, bytes: total)
            }
        }
    }

    private mutating func finish(_ h: HTTPRequestHead) -> HTTPRequest {
        let request = HTTPRequest(head: h, body: body)
        body = Data()
        state = .head
        headScanned = 0
        hasPartialRequest = bufferedByteCount > 0
        return request
    }

    private mutating func compact() {
        if start == buffer.count {
            buffer.removeAll(keepingCapacity: buffer.count <= 64 * 1024)
            start = 0
        } else if start > 0 {
            buffer.removeFirst(start)
            start = 0
        }
    }

    /// Takes one CRLF-terminated line, without the CRLF, or nil if it has not fully arrived.
    private mutating func takeLine(limit: Int, overflow: HTTPWireError) throws -> ArraySlice<UInt8>? {
        var i = start
        while i + 1 < buffer.count {
            if buffer[i] == 0x0D && buffer[i + 1] == 0x0A {
                let line = buffer[start..<i]
                start = i + 2
                return line
            }
            i += 1
        }
        if bufferedByteCount > limit { throw overflow }
        return nil
    }

    // MARK: Head

    private mutating func parseHead() throws -> HTTPRequestHead? {
        // RFC 9112 lets a server ignore empty lines before a request line; some clients send a
        // stray CRLF after a body.
        while bufferedByteCount >= 2 && buffer[start] == 0x0D && buffer[start + 1] == 0x0A {
            start += 2
            headScanned = 0
        }
        if bufferedByteCount == 1 && buffer[start] == 0x0D { return nil }

        var i = max(start, start + headScanned - 3)
        var end: Int?
        while i + 3 < buffer.count {
            if buffer[i] == 0x0D && buffer[i + 1] == 0x0A && buffer[i + 2] == 0x0D && buffer[i + 3] == 0x0A {
                end = i
                break
            }
            i += 1
        }
        guard let end else {
            headScanned = bufferedByteCount
            if bufferedByteCount > Self.maxHeadBytes { throw HTTPWireError.headTooLarge }
            return nil
        }
        guard end + 4 - start <= Self.maxHeadBytes else { throw HTTPWireError.headTooLarge }
        let lines = Self.splitLines(buffer[start..<end])
        start = end + 4
        headScanned = 0
        return try Self.parseHead(lines: lines)
    }

    private static func splitLines(_ bytes: ArraySlice<UInt8>) -> [ArraySlice<UInt8>] {
        var lines: [ArraySlice<UInt8>] = []
        var lineStart = bytes.startIndex
        var i = bytes.startIndex
        while i < bytes.endIndex {
            if bytes[i] == 0x0D && i + 1 < bytes.endIndex && bytes[i + 1] == 0x0A {
                lines.append(bytes[lineStart..<i])
                i += 2
                lineStart = i
            } else {
                i += 1
            }
        }
        lines.append(bytes[lineStart..<bytes.endIndex])
        return lines
    }

    static func parseHead(lines: [ArraySlice<UInt8>]) throws -> HTTPRequestHead {
        guard let requestLine = lines.first else { throw HTTPWireError.malformed("empty request") }
        for line in lines where line.contains(0x0D) || line.contains(0x0A) {
            throw HTTPWireError.malformed("bare CR or LF in request head")
        }
        let parts = requestLine.split(separator: 0x20, omittingEmptySubsequences: false)
        guard parts.count == 3 else { throw HTTPWireError.malformed("malformed request line") }
        let method = String(decoding: parts[0], as: UTF8.self)
        guard !parts[0].isEmpty, HTTPHeaders.isValidName(method) else {
            throw HTTPWireError.malformed("malformed method")
        }
        guard methods.contains(method) else { throw HTTPWireError.notImplemented("method not supported") }

        let targetBytes = parts[1]
        guard targetBytes.count <= maxTargetBytes else { throw HTTPWireError.targetTooLong }
        guard targetBytes.first == 0x2F, targetBytes.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else {
            throw HTTPWireError.malformed("request target must be an origin-form path")
        }
        let target = String(decoding: targetBytes, as: UTF8.self)

        let versionText = String(decoding: parts[2], as: UTF8.self)
        let version: HTTPVersion
        switch versionText {
        case "HTTP/1.1": version = .http11
        case "HTTP/1.0": version = .http10
        default:
            let v = Array(parts[2])
            let looksLikeHTTP = v.count == 8 && versionText.hasPrefix("HTTP/") && v[6] == 0x2E
                && (0x30...0x39).contains(v[5]) && (0x30...0x39).contains(v[7])
            throw looksLikeHTTP ? HTTPWireError.versionNotSupported : HTTPWireError.malformed("malformed HTTP version")
        }

        var headers = HTTPHeaders()
        for line in lines.dropFirst() {
            guard headers.fields.count < maxHeaderFields else { throw HTTPWireError.headTooLarge }
            let field = try parseField(line)
            headers.add(field.name, field.value)
        }
        try checkFraming(headers, version: version)
        return HTTPRequestHead(method: method, target: target, version: version, headers: headers)
    }

    private static func parseField(_ line: ArraySlice<UInt8>) throws -> HTTPHeaders.Field {
        guard let first = line.first else { throw HTTPWireError.malformed("empty header line") }
        guard first != 0x20 && first != 0x09 else { throw HTTPWireError.malformed("obsolete header line folding") }
        guard let colon = line.firstIndex(of: 0x3A) else { throw HTTPWireError.malformed("header without colon") }
        let name = String(decoding: line[line.startIndex..<colon], as: UTF8.self)
        guard HTTPHeaders.isValidName(name) else { throw HTTPWireError.malformed("invalid header name") }
        var raw = line[(colon + 1)...]
        while let b = raw.first, b == 0x20 || b == 0x09 { raw = raw.dropFirst() }
        while let b = raw.last, b == 0x20 || b == 0x09 { raw = raw.dropLast() }
        // Control characters other than tab have no business in a header value.
        guard raw.allSatisfy({ $0 == 0x09 || ($0 >= 0x20 && $0 != 0x7F) }),
              let value = String(bytes: raw, encoding: .utf8), HTTPHeaders.isValidValue(value) else {
            throw HTTPWireError.malformed("invalid header value")
        }
        return HTTPHeaders.Field(name: name, value: value)
    }

    /// Exactly one way of finding the end of the body is allowed. Two framings that disagree are
    /// how a request is smuggled past one parser into the next.
    private static func checkFraming(_ headers: HTTPHeaders, version: HTTPVersion) throws {
        let hosts = headers.values("host")
        if hosts.count > 1 || (version == .http11 && hosts.isEmpty) {
            throw HTTPWireError.malformed("exactly one Host header is required")
        }
        let te = headers.values("transfer-encoding")
        let cl = headers.values("content-length")
        if !te.isEmpty && !cl.isEmpty {
            throw HTTPWireError.malformed("both Content-Length and Transfer-Encoding")
        }
        if !te.isEmpty {
            guard version == .http11 else { throw HTTPWireError.malformed("Transfer-Encoding on HTTP/1.0") }
            let codings = te.flatMap { $0.split(separator: ",") }
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard codings == ["chunked"] else { throw HTTPWireError.notImplemented("transfer coding not supported") }
        }
        if !cl.isEmpty { _ = try contentLength(cl) }
    }

    /// Every Content-Length value (repeated fields and comma lists alike) must be the same
    /// decimal number.
    static func contentLength(_ values: [String]) throws -> Int {
        var result: Int?
        for item in values.flatMap({ $0.split(separator: ",", omittingEmptySubsequences: false) }) {
            let digits = item.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            guard !digits.isEmpty, digits.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
                throw HTTPWireError.malformed("invalid Content-Length")
            }
            // Anything with this many digits is far beyond the limit; avoids integer overflow.
            let n = digits.utf8.count > 12 ? Int.max : Int(digits) ?? Int.max
            if let r = result, r != n { throw HTTPWireError.malformed("conflicting Content-Length values") }
            result = n
        }
        guard let n = result else { throw HTTPWireError.malformed("invalid Content-Length") }
        guard n <= maxBodyBytes else { throw HTTPWireError.bodyTooLarge }
        return n
    }

    private mutating func beginBody(_ h: HTTPRequestHead) throws -> HTTPRequest? {
        if !h.headers.values("transfer-encoding").isEmpty {
            state = .chunkSize(h)
            return nil
        }
        let cl = h.headers.values("content-length")
        let length = cl.isEmpty ? 0 : try Self.contentLength(cl)
        if length == 0 { return finish(h) }
        state = .fixed(h, remaining: length)
        return nil
    }

    /// `1*HEXDIG [ BWS ";" chunk-ext ]`. Extensions are skipped; their characters are still
    /// checked so a stray CR or control byte cannot hide in them.
    static func chunkSize(_ line: ArraySlice<UInt8>) throws -> Int {
        var size = 0
        var significant = 0
        var sawDigit = false
        var i = line.startIndex
        while i < line.endIndex, let v = hexValue(line[i]) {
            sawDigit = true
            // Leading zeros are harmless; fifteen significant hex digits already exceed any limit.
            if size > 0 || v > 0 { significant += 1 }
            guard significant <= 15 else { throw HTTPWireError.bodyTooLarge }
            size = size * 16 + v
            i += 1
        }
        guard sawDigit else { throw HTTPWireError.malformed("invalid chunk size") }
        while i < line.endIndex, line[i] == 0x20 || line[i] == 0x09 { i += 1 }
        if i < line.endIndex {
            guard line[i] == 0x3B, line[i...].allSatisfy({ $0 == 0x09 || ($0 >= 0x20 && $0 != 0x7F) }) else {
                throw HTTPWireError.malformed("invalid chunk extension")
            }
        }
        return size
    }

    private static func hexValue(_ b: UInt8) -> Int? {
        switch b {
        case 0x30...0x39: return Int(b - 0x30)
        case 0x41...0x46: return Int(b - 0x41 + 10)
        case 0x61...0x66: return Int(b - 0x61 + 10)
        default: return nil
        }
    }
}

// MARK: Responses

/// How a response body is delimited on the wire.
public enum HTTPBodyFraming: Equatable, Sendable {
    /// No body at all: HEAD, 204 and 304.
    case none
    case contentLength(Int)
    case chunked
    /// HTTP/1.0 clients do not understand chunked; the body ends when the connection closes.
    case untilClose
}

/// Response serialization. Everything written goes through `head`, which drops any header that
/// fails validation, so a value taken from upstream can never split the response.
public enum HTTPWire {
    public static let lastChunk = Data("0\r\n\r\n".utf8)
    public static let continueResponse = Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)

    /// Headers that describe one connection, not the message; the server owns these.
    static let hopByHop: [String] = ["connection", "keep-alive", "transfer-encoding", "upgrade",
                                     "proxy-connection", "trailer", "te"]

    public static func head(status: Int, headers: HTTPHeaders) -> Data {
        let code = (100...999).contains(status) ? status : 500
        var s = "HTTP/1.1 \(code) \(reasonPhrase(code))\r\n"
        for f in headers.fields where HTTPHeaders.isValidName(f.name) && HTTPHeaders.isValidValue(f.value) {
            s += f.name + ": " + f.value + "\r\n"
        }
        s += "\r\n"
        return Data(s.utf8)
    }

    /// One chunk of a chunked body. Empty input yields no bytes, because an empty chunk would
    /// be read as the end of the body.
    public static func chunk(_ data: Data) -> Data {
        guard !data.isEmpty else { return Data() }
        var out = Data(String(data.count, radix: 16).utf8)
        out.append(contentsOf: [0x0D, 0x0A])
        out.append(data)
        out.append(contentsOf: [0x0D, 0x0A])
        return out
    }

    public static func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 100: return "Continue"
        case 200: return "OK"
        case 201: return "Created"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 206: return "Partial Content"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 304: return "Not Modified"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 408: return "Request Timeout"
        case 409: return "Conflict"
        case 413: return "Content Too Large"
        case 414: return "URI Too Long"
        case 415: return "Unsupported Media Type"
        case 422: return "Unprocessable Content"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 504: return "Gateway Timeout"
        case 505: return "HTTP Version Not Supported"
        case 529: return "Overloaded"
        default: return "Status"
        }
    }

    /// Decides the framing of a reply to `request` and returns the headers to send with it.
    /// The handler's own connection-level headers are replaced; a Content-Length it supplies is
    /// kept (and then enforced by the server), otherwise the body is chunked.
    public static func prepareResponse(status: Int, headers: HTTPHeaders,
                                       request: HTTPRequestHead) -> (headers: HTTPHeaders, framing: HTTPBodyFraming,
                                                                     close: Bool) {
        var h = headers
        for name in hopByHop { h.remove(name) }
        var close = request.wantsClose
        let declared = h.values("content-length")
        let length = declared.isEmpty ? nil : try? HTTPRequestParser.contentLength(declared)
        h.remove("content-length")

        let framing: HTTPBodyFraming
        if status == 204 || (100...199).contains(status) {
            framing = .none
        } else if request.method == "HEAD" || status == 304 {
            if let length { h.add("content-length", String(length)) }
            framing = .none
        } else if let length {
            h.add("content-length", String(length))
            framing = .contentLength(length)
        } else if request.version == .http10 {
            framing = .untilClose
            close = true
        } else {
            h.add("transfer-encoding", "chunked")
            framing = .chunked
        }
        if close { h.add("connection", "close") }
        return (h, framing, close)
    }

    /// A complete short plain-text reply the server sends on its own (errors). Always closes.
    public static func plainReply(status: Int, message: String, headOnly: Bool = false) -> Data {
        let body = Data((message + "\n").utf8)
        var h = HTTPHeaders()
        h.add("content-type", "text/plain; charset=utf-8")
        h.add("content-length", String(body.count))
        h.add("connection", "close")
        var out = head(status: status, headers: h)
        if !headOnly { out.append(body) }
        return out
    }
}

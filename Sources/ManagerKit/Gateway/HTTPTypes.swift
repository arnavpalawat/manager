import Foundation

/// An ordered header list with case-insensitive names. Order and duplicates are preserved
/// because the gateway forwards Claude Code's headers to Anthropic untouched.
public struct HTTPHeaders: Equatable, Sendable {
    public struct Field: Equatable, Sendable {
        public var name: String
        public var value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    public private(set) var fields: [Field]

    public init(_ fields: [Field] = []) { self.fields = fields }

    public init(_ pairs: [(String, String)]) {
        fields = pairs.map { Field(name: $0.0, value: $0.1) }
    }

    /// The first value for `name`, compared case-insensitively.
    public subscript(_ name: String) -> String? {
        fields.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    public func values(_ name: String) -> [String] {
        fields.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    }

    public mutating func add(_ name: String, _ value: String) {
        fields.append(Field(name: name, value: value))
    }

    /// Replaces every field called `name` with one, kept at the position of the first.
    public mutating func set(_ name: String, _ value: String) {
        if let i = fields.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            fields[i].value = value
            var seenFirst = false
            fields.removeAll {
                guard $0.name.caseInsensitiveCompare(name) == .orderedSame else { return false }
                if !seenFirst { seenFirst = true; return false }
                return true
            }
        } else {
            add(name, value)
        }
    }

    public mutating func remove(_ name: String) {
        fields.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Header names must be RFC 9110 tokens and values must not contain CR, LF or NUL. The
    /// parser rejects anything else, and nothing invalid is ever written to a socket.
    public static func isValidName(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "!#$%&'*+-.^_`|~".unicodeScalars.contains($0))
        }
    }

    public static func isValidValue(_ s: String) -> Bool {
        s.unicodeScalars.allSatisfy { $0 != "\r" && $0 != "\n" && $0 != "\0" }
    }
}

/// One Server-Sent Event. `event` is nil when the stream only sends `data:` lines.
public struct SSEEvent: Equatable, Sendable {
    public var event: String?
    public var data: String

    public init(event: String? = nil, data: String) {
        self.event = event
        self.data = data
    }
}

/// A request Claude Code sent to the gateway, after the `/p/<pane>/<secret>` prefix has been
/// checked and removed.
public struct GatewayRequest: Sendable {
    public var pane: UUID
    public var method: String
    /// The path after the prefix, starting with `/`, without the query. Example: `/v1/messages`.
    public var path: String
    /// The raw query string without `?`, or nil.
    public var query: String?
    public var headers: HTTPHeaders
    public var body: Data

    public init(pane: UUID, method: String, path: String, query: String? = nil,
                headers: HTTPHeaders = HTTPHeaders(), body: Data = Data()) {
        self.pane = pane
        self.method = method
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body
    }
}

/// A request the gateway sends to a vendor.
public struct OutboundRequest: Sendable {
    public var method: String
    public var url: URL
    public var headers: HTTPHeaders
    public var body: Data

    public init(method: String, url: URL, headers: HTTPHeaders = HTTPHeaders(), body: Data = Data()) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }
}

/// A vendor's reply: the head arrives first, the body as a stream so replies can be relayed to
/// Claude Code while they are still being generated. The body bytes are already decoded (no
/// gzip or brotli), so `Content-Encoding` and `Content-Length` from `headers` must not be
/// relayed as-is.
public struct InboundResponse: Sendable {
    public var status: Int
    public var headers: HTTPHeaders
    public var body: AsyncThrowingStream<Data, Error>

    public init(status: Int, headers: HTTPHeaders, body: AsyncThrowingStream<Data, Error>) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    /// Reads the whole body, up to `limit` bytes; anything beyond is dropped. For error bodies.
    public func collect(limit: Int = 1 << 20) async throws -> Data {
        var data = Data()
        for try await chunk in body where data.count < limit {
            data.append(chunk.prefix(limit - data.count))
        }
        return data
    }
}

/// The network seam. Production uses URLSession; tests script replies.
public protocol HTTPTransport: Sendable {
    func send(_ request: OutboundRequest) async throws -> InboundResponse
}

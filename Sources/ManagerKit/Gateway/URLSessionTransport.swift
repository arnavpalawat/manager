import Foundation

/// Why `URLSessionTransport` refused or lost a request. Deliberately carries no URL, header or
/// body: an upstream URL can hold an API key in its query and every request holds a credential
/// header, so nothing from the request may reach an error message or a log.
public enum TransportError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The scheme is not https, the host is not allow-listed, or the URL has a user, password
    /// or non-default port.
    case disallowedURL
    /// The method or a header name or value is not one the transport will put on the wire.
    case invalidRequest
    /// The reply was not HTTP.
    case invalidResponse
    /// `invalidate()` was called; the transport serves nothing more.
    case invalidated
    /// The connection failed. `code` is the `URLError.Code` raw value; the original error is
    /// dropped because its user info names the failing URL.
    case network(code: Int)

    public var description: String {
        switch self {
        case .disallowedURL: return "upstream URL not allowed"
        case .invalidRequest: return "upstream request has an invalid method or header"
        case .invalidResponse: return "upstream reply was not HTTP"
        case .invalidated: return "transport shut down"
        case .network(let code): return "upstream connection failed (URLError \(code))"
        }
    }
}

/// The production `HTTPTransport`: one ephemeral `URLSession` whose delegate hands back the
/// reply head as soon as it arrives and streams the body chunk by chunk, so the gateway can
/// relay a model reply while it is still being generated.
///
/// The session keeps no cookies, cache or credentials, never follows redirects (that would
/// resend a credential header to whatever host the redirect names), and leaves server trust
/// to the system's default evaluation. Only https URLs on allow-listed hosts are sent.
///
/// The session retains this object as its delegate until `invalidate()` is called, which the
/// app does at shutdown; the transport is meant to live for the whole app run.
public final class URLSessionTransport: NSObject, HTTPTransport, @unchecked Sendable {
    /// Every host a vendor adapter or credential source may talk to.
    public static let productionAllowedHosts: Set<String> = [
        "api.anthropic.com",
        "api.openai.com",
        "chatgpt.com",
        "auth.openai.com",
        "generativelanguage.googleapis.com",
        "cloudcode-pa.googleapis.com",
        "oauth2.googleapis.com",
    ]

    /// Header names URLSession manages itself, plus hop-by-hop headers that describe the
    /// client's connection to the gateway rather than the gateway's connection upstream.
    /// Setting any of them on a URLRequest is undefined or wrong, so they are skipped.
    static let managedHeaderNames: Set<String> = [
        "host", "content-length", "connection", "accept-encoding",
        "transfer-encoding", "te", "keep-alive", "upgrade", "proxy-connection",
    ]

    static let allowedMethods: Set<String> = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]

    /// Seconds without a single byte before a request fails. Model replies can sit silent for
    /// minutes while the model thinks, so this is generous.
    static let idleTimeout: TimeInterval = 600
    /// Upper bound for one whole reply, however long it keeps streaming.
    static let resourceTimeout: TimeInterval = 6 * 60 * 60

    // MARK: State

    private struct Head {
        var status: Int
        var headers: HTTPHeaders
    }

    /// Per-task state, keyed by `URLSessionTask.taskIdentifier` and removed when the task
    /// completes. The body stream itself is never stored here: holding it would keep the stream
    /// alive after the consumer drops it, and dropping it is how a consumer cancels.
    private struct TaskState {
        var head: CheckedContinuation<Head, Error>?
        var body: AsyncThrowingStream<Data, Error>.Continuation
    }

    private let allowedHosts: Set<String>
    private let allowsLoopbackHTTP: Bool
    private let lock = NSLock()
    private var states: [Int: TaskState] = [:]
    private var isInvalidated = false
    /// Assigned once in `init` (the session needs `self` as its delegate) and never changed.
    private var session: URLSession!

    /// - Parameter allowedHosts: hosts requests may go to, matched exactly after lowercasing.
    ///   Production passes `productionAllowedHosts`.
    public convenience init(allowedHosts: Set<String>) {
        self.init(allowedHosts: allowedHosts, allowsLoopbackHTTP: false)
    }

    /// `allowsLoopbackHTTP` additionally permits plain `http://127.0.0.1:<any port>`, for tests
    /// that run a local server. Production never sets it.
    init(allowedHosts: Set<String>, allowsLoopbackHTTP: Bool) {
        self.allowedHosts = Set(allowedHosts.map { $0.lowercased() })
        self.allowsLoopbackHTTP = allowsLoopbackHTTP
        super.init()
        let queue = OperationQueue()
        queue.name = "URLSessionTransport"
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: Self.makeConfiguration(), delegate: self, delegateQueue: queue)
    }

    static func makeConfiguration() -> URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.httpCookieStorage = nil
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCredentialStorage = nil
        c.waitsForConnectivity = false
        c.timeoutIntervalForRequest = idleTimeout
        c.timeoutIntervalForResource = resourceTimeout
        c.httpMaximumConnectionsPerHost = 16
        return c
    }

    /// The live session's configuration, for tests.
    var sessionConfiguration: URLSessionConfiguration { session.configuration }

    /// Requests in flight, for tests that check state is cleaned up.
    var activeTaskCount: Int { locked { states.count } }

    /// Cancels everything in flight and refuses new requests. Called at app shutdown; also
    /// breaks the retain cycle between the session and its delegate.
    public func invalidate() {
        let pending: [TaskState] = locked {
            isInvalidated = true
            defer { states.removeAll() }
            return Array(states.values)
        }
        for state in pending {
            state.head?.resume(throwing: TransportError.invalidated)
            state.body.finish(throwing: TransportError.invalidated)
        }
        session.invalidateAndCancel()
    }

    // MARK: Sending

    /// Starts the request and returns when the reply head has arrived. URLSession reports the
    /// head together with the first body bytes rather than on its own, so a vendor that sends
    /// a head and then stays silent is seen only when it sends something. The body is streamed:
    /// it is buffered without bound, because URLSession pushes delegate data and offers no
    /// pull-based backpressure. In practice the consumer is a write to a local socket, far
    /// faster than any vendor generates tokens, and a reply is at most a few megabytes.
    ///
    /// Cancelling the calling task, cancelling the task iterating the body, or dropping the
    /// body stream cancels the upstream request.
    public func send(_ request: OutboundRequest) async throws -> InboundResponse {
        let urlRequest = try makeURLRequest(request)
        try Task.checkCancellation()

        let (body, continuation) = AsyncThrowingStream.makeStream(of: Data.self, throwing: Error.self,
                                                                   bufferingPolicy: .unbounded)
        let task: URLSessionDataTask = try locked {
            guard !isInvalidated else { throw TransportError.invalidated }
            let task = session.dataTask(with: urlRequest)
            states[task.taskIdentifier] = TaskState(head: nil, body: continuation)
            return task
        }
        let id = task.taskIdentifier
        continuation.onTermination = { termination in
            if case .cancelled = termination { task.cancel() }
        }

        let head = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (headContinuation: CheckedContinuation<Head, Error>) in
                let registered: Bool = locked {
                    guard states[id] != nil else { return false }
                    states[id]?.head = headContinuation
                    return true
                }
                if registered {
                    task.resume()
                } else {
                    headContinuation.resume(throwing: TransportError.invalidated)
                }
            }
        } onCancel: {
            task.cancel()
        }
        return InboundResponse(status: head.status, headers: head.headers, body: body)
    }

    /// Validates everything that reaches the network before any connection is made.
    func makeURLRequest(_ request: OutboundRequest) throws -> URLRequest {
        guard isAllowed(request.url) else { throw TransportError.disallowedURL }
        guard Self.allowedMethods.contains(request.method) else { throw TransportError.invalidRequest }
        var r = URLRequest(url: request.url)
        r.httpMethod = request.method
        r.httpShouldHandleCookies = false
        for field in request.headers.fields {
            guard HTTPHeaders.isValidName(field.name), HTTPHeaders.isValidValue(field.value) else {
                throw TransportError.invalidRequest
            }
            guard !Self.managedHeaderNames.contains(field.name.lowercased()) else { continue }
            r.addValue(field.value, forHTTPHeaderField: field.name)
        }
        if !request.body.isEmpty { r.httpBody = request.body }
        return r
    }

    func isAllowed(_ url: URL) -> Bool {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.percentEncodedUser == nil, c.percentEncodedPassword == nil,
              let scheme = c.scheme?.lowercased(), let host = c.percentEncodedHost?.lowercased() else { return false }
        if scheme == "https", allowedHosts.contains(host), c.port == nil || c.port == 443 { return true }
        return allowsLoopbackHTTP && scheme == "http" && host == "127.0.0.1"
    }

    // MARK: Helpers

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Takes the head continuation so it is resumed exactly once.
    private func takeHead(_ id: Int) -> CheckedContinuation<Head, Error>? {
        locked {
            defer { states[id]?.head = nil }
            return states[id]?.head
        }
    }

    /// Replaces the system error with one that carries only its code; see `TransportError`.
    private func sanitized(_ error: Error) -> Error {
        if let e = error as? TransportError { return e }
        let code = (error as NSError).code
        if code == URLError.cancelled.rawValue {
            return locked { isInvalidated } ? TransportError.invalidated : CancellationError()
        }
        return TransportError.network(code: code)
    }

    /// Upstream header names and values are untrusted; anything that could not be written back
    /// to a socket is dropped. URLSession exposes headers as a dictionary, so repeated names
    /// arrive already joined with ", " and the original order is lost; they are sorted by name
    /// so the result is at least deterministic.
    static func headers(from response: HTTPURLResponse) -> HTTPHeaders {
        var pairs: [(String, String)] = []
        for (key, value) in response.allHeaderFields {
            guard let name = key as? String, let value = value as? String,
                  HTTPHeaders.isValidName(name), HTTPHeaders.isValidValue(value) else { continue }
            pairs.append((name, value))
        }
        pairs.sort { $0.0.lowercased() < $1.0.lowercased() }
        return HTTPHeaders(pairs)
    }
}

// MARK: URLSessionDataDelegate

extension URLSessionTransport: URLSessionDataDelegate {
    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let head = takeHead(dataTask.taskIdentifier)
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            head?.resume(throwing: TransportError.invalidResponse)
            return
        }
        completionHandler(.allow)
        head?.resume(returning: Head(status: http.statusCode, headers: Self.headers(from: http)))
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let body = locked { states[dataTask.taskIdentifier]?.body }
        body?.yield(data)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let state = locked({ states.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let error {
            let clean = sanitized(error)
            state.head?.resume(throwing: clean)
            state.body.finish(throwing: clean)
        } else {
            // A task that completes without a head is not an HTTP exchange.
            state.head?.resume(throwing: TransportError.invalidResponse)
            state.body.finish()
        }
    }

    /// Never follow a redirect: it would resend the credential header to the host it names.
    /// Completing with nil makes URLSession deliver the 3xx reply itself.
    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                           completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                           willCacheResponse proposedResponse: CachedURLResponse,
                           completionHandler: @escaping (CachedURLResponse?) -> Void) {
        completionHandler(nil)
    }
}

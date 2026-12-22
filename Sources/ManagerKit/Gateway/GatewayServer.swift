import Foundation
import Network
import Security

public enum GatewayServerError: Error, Equatable, Sendable {
    /// The listener could not bind. Carries the system's error text, which names no secret.
    case listenerFailed(String)
    /// The listener did not become ready in time.
    case timedOut
    /// `start()` after `stop()`: a stopped server is finished; make a new one.
    case stopped
    /// The client went away, or the server was stopped, while a reply was being written.
    case connectionClosed
    /// The handler called the sink out of order or with an invalid status, or wrote more bytes
    /// than the Content-Length it declared.
    case invalidResponse
}

/// The account gateway's local HTTP endpoint. Claude Code panes reach it through
/// `ANTHROPIC_BASE_URL`; every request must carry the pane's UUID and this server's secret in
/// its path, so other local processes, and browser pages that might try to reach a loopback
/// port, can never spend the user's accounts.
///
/// It listens on IPv4 loopback only, on a port the OS assigns, which guarantees no other
/// program is already listening there.
public final class GatewayServer: @unchecked Sendable {
    struct Limits: Sendable {
        var maxConnections = 256
        /// A kept-alive connection with no request in flight is closed after this long.
        var idleTimeout: TimeInterval = 120
        /// A request head that has started but not finished must complete within this long.
        var headTimeout: TimeInterval = 30
        var readyTimeout: TimeInterval = 5
    }

    private enum Phase { case idle, running, stopped }

    private let handler: GatewayHandling
    private let secret: String
    let limits: Limits
    private let queue = DispatchQueue(label: "Manager.GatewayServer")
    /// Serializes `start()` so two callers cannot create two listeners.
    private let startLock = NSLock()
    private let lock = NSLock()
    private var phase = Phase.idle
    private var listener: NWListener?
    private var boundPort: UInt16?
    private var connections: [ObjectIdentifier: GatewayConnection] = [:]
    private var accepted = 0

    public convenience init(handler: GatewayHandling, secret: String = GatewayServer.makeSecret()) {
        self.init(handler: handler, secret: secret, limits: Limits())
    }

    init(handler: GatewayHandling, secret: String, limits: Limits) {
        self.handler = handler
        self.secret = secret
        self.limits = limits
    }

    deinit {
        listener?.cancel()
    }

    // MARK: Lifecycle

    /// Binds and returns the port, waiting (bounded) until the listener is ready. Calling it
    /// again while running returns the same port.
    public func start() throws -> UInt16 {
        startLock.lock()
        defer { startLock.unlock() }
        lock.lock()
        switch phase {
        case .stopped:
            lock.unlock()
            throw GatewayServerError.stopped
        case .running:
            let p = boundPort
            lock.unlock()
            if let p { return p }
            throw GatewayServerError.stopped
        case .idle:
            lock.unlock()
        }

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        params.acceptLocalOnly = true
        params.allowLocalEndpointReuse = true
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        let l: NWListener
        do {
            l = try NWListener(using: params)
        } catch {
            throw GatewayServerError.listenerFailed(String(describing: error))
        }

        let ready = ReadySignal()
        l.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.finish(nil)
            case .failed(let e): ready.finish(String(describing: e))
            case .cancelled: ready.finish("listener cancelled")
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.start(queue: queue)

        guard let outcome = ready.wait(timeout: limits.readyTimeout) else {
            l.cancel()
            throw GatewayServerError.timedOut
        }
        if let failure = outcome {
            l.cancel()
            throw GatewayServerError.listenerFailed(failure)
        }
        guard let port = l.port?.rawValue, port != 0 else {
            l.cancel()
            throw GatewayServerError.listenerFailed("no port assigned")
        }

        lock.lock()
        if phase == .stopped {
            lock.unlock()
            l.cancel()
            throw GatewayServerError.stopped
        }
        phase = .running
        listener = l
        boundPort = port
        lock.unlock()
        return port
    }

    /// Cancels the listener and every open connection, which cancels every running handler.
    /// Final: the server cannot be started again.
    public func stop() {
        lock.lock()
        phase = .stopped
        let l = listener
        listener = nil
        boundPort = nil
        let open = Array(connections.values)
        connections = [:]
        lock.unlock()
        l?.stateUpdateHandler = nil
        l?.newConnectionHandler = nil
        l?.cancel()
        open.forEach { $0.close() }
    }

    public var port: UInt16? {
        lock.lock()
        defer { lock.unlock() }
        return boundPort
    }

    /// What a pane's `ANTHROPIC_BASE_URL` is set to. Nil before `start()`, after `stop()`, or if
    /// the secret given at init would not make a valid URL.
    public func baseURL(for pane: UUID) -> String? {
        guard let port else { return nil }
        let url = "http://127.0.0.1:\(port)/p/\(pane.uuidString.uppercased())/\(secret)"
        return Self.isValidBaseURL(url) ? url : nil
    }

    // MARK: Secrets and URLs

    /// 32 random bytes as unpadded base64url: 43 characters, safe in a URL path segment.
    public static func makeSecret() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for i in bytes.indices { bytes[i] = rng.next() }
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static let baseURLPattern = try? NSRegularExpression(
        pattern: "\\Ahttp://127\\.0\\.0\\.1:[0-9]{1,5}/p/[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}"
            + "/[A-Za-z0-9_-]{20,64}\\z")

    /// The value is written into a shell environment, so it must match this shape exactly.
    /// `\z` rather than `$`, which would also accept a trailing newline.
    public static func isValidBaseURL(_ s: String) -> Bool {
        guard let re = baseURLPattern, s.utf8.count <= 200 else { return false }
        return re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    // MARK: Admission

    struct Rejection: Equatable, Error {
        var status: Int
        var message: String
    }

    struct Admitted: Equatable {
        var pane: UUID
        var path: String
        var query: String?
    }

    /// Decides whether a request head may reach the handler. Runs before the body is read, so
    /// a stranger is turned away without the server buffering anything they send.
    static func admit(_ head: HTTPRequestHead, secret: String, port: UInt16) -> Result<Admitted, Rejection> {
        let notFound = Rejection(status: 404, message: "not found")
        let target = head.target
        let pathPart: Substring
        var query: String?
        if let q = target.firstIndex(of: "?") {
            pathPart = target[..<q]
            let rest = target[target.index(after: q)...]
            query = rest.isEmpty ? nil : String(rest)
        } else {
            pathPart = Substring(target)
        }

        guard pathPart.hasPrefix("/p/") else { return .failure(notFound) }
        let afterP = pathPart.dropFirst(3)
        guard let slash1 = afterP.firstIndex(of: "/"), let pane = UUID(uuidString: String(afterP[..<slash1])),
              afterP[..<slash1].utf8.count == 36 else {
            return .failure(notFound)
        }
        let afterPane = afterP[afterP.index(after: slash1)...]
        let slash2 = afterPane.firstIndex(of: "/") ?? afterPane.endIndex
        guard constantTimeEqual(afterPane[..<slash2], secret) else { return .failure(notFound) }
        let path = String(afterPane[slash2...])

        let hosts = head.headers.values("host")
        let allowed = ["127.0.0.1:\(port)", "localhost:\(port)"]
        guard hosts.count == 1, allowed.contains(hosts[0].lowercased()) else {
            return .failure(Rejection(status: 400, message: "bad host"))
        }
        guard head.headers.values("origin").isEmpty else {
            return .failure(Rejection(status: 403, message: "browser requests are not allowed"))
        }
        guard isSafePath(path) else { return .failure(Rejection(status: 400, message: "bad path")) }
        return .success(Admitted(pane: pane, path: path, query: query))
    }

    /// The remaining path is forwarded upstream, so nothing that could climb or re-root it is
    /// allowed, in plain or percent-encoded form.
    static func isSafePath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.contains("//"), !path.contains("\\") else { return false }
        let lower = path.lowercased()
        for encoded in ["%2f", "%2e", "%5c", "%00"] where lower.contains(encoded) { return false }
        return !path.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }

    /// Compares every byte regardless of where the first difference is, so response timing
    /// does not reveal how much of a guessed secret was right.
    static func constantTimeEqual<S: StringProtocol>(_ given: S, _ secret: String) -> Bool {
        let a = Array(given.utf8)
        let b = Array(secret.utf8)
        guard !b.isEmpty else { return false }
        var diff = UInt8(a.count == b.count ? 0 : 1)
        for i in 0..<b.count {
            diff |= (i < a.count ? a[i] : 0) ^ b[i]
        }
        return diff == 0
    }

    // MARK: Connections

    private func accept(_ c: NWConnection) {
        lock.lock()
        guard phase == .running, let port = boundPort, connections.count < limits.maxConnections,
              Self.isLoopback(c.endpoint) else {
            lock.unlock()
            c.cancel()
            return
        }
        let conn = GatewayConnection(nw: c, handler: handler, secret: secret, port: port, limits: limits) {
            [weak self] closed in
            self?.remove(closed)
        }
        connections[ObjectIdentifier(conn)] = conn
        accepted += 1
        lock.unlock()
        conn.start()
    }

    private func remove(_ conn: GatewayConnection) {
        lock.lock()
        connections[ObjectIdentifier(conn)] = nil
        lock.unlock()
    }

    /// Connections ever accepted; lets tests see whether a client reused its connection.
    var acceptedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return accepted
    }

    var openConnectionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return connections.count
    }

    /// `acceptLocalOnly` already guarantees this; checked again so a change in Network.framework
    /// behaviour cannot silently expose the gateway.
    private static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let a): return a.isLoopback
        case .ipv6(let a): return a.isLoopback
        default: return false
        }
    }
}

/// One-shot result of waiting for the listener: nil while pending, then the failure text or nil
/// for success.
private final class ReadySignal: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var result: String??

    func finish(_ failure: String?) {
        lock.lock()
        defer { lock.unlock() }
        guard result == nil else { return }
        result = .some(failure)
        semaphore.signal()
    }

    func wait(timeout: TimeInterval) -> String?? {
        guard semaphore.wait(timeout: .now() + timeout) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return result
    }
}

// MARK: Connection

/// One client socket. Network callbacks, parsing and timers run on `queue`; the handler runs in
/// a Task and reaches the socket only through `send`, which is safe from any thread.
final class GatewayConnection: @unchecked Sendable {
    /// While a handler is running, at most this much of a pipelined next request is buffered;
    /// beyond it reading pauses until the reply is done.
    static let maxBufferedWhileBusy = 1 << 20

    private let nw: NWConnection
    private let handler: GatewayHandling
    private let secret: String
    private let port: UInt16
    private let limits: GatewayServer.Limits
    private let onClose: @Sendable (GatewayConnection) -> Void
    private let queue = DispatchQueue(label: "Manager.GatewayConnection")

    // Guarded by `lock`; touched from the handler's Task and from `stop()`.
    private let lock = NSLock()
    private var closed = false
    private var task: Task<Void, Never>?
    private var pendingSends: [Int: CheckedContinuation<Void, Error>] = [:]
    private var nextSendID = 0

    // Only touched on `queue`.
    private var parser = HTTPRequestParser()
    private var busy = false
    private var closing = false
    private var readPaused = false
    private var headChecked = false
    private var headTimerArmed = false
    private var timerGeneration = 0

    init(nw: NWConnection, handler: GatewayHandling, secret: String, port: UInt16, limits: GatewayServer.Limits,
         onClose: @escaping @Sendable (GatewayConnection) -> Void) {
        self.nw = nw
        self.handler = handler
        self.secret = secret
        self.port = port
        self.limits = limits
        self.onClose = onClose
    }

    func start() {
        nw.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        nw.start(queue: queue)
        queue.async {
            self.armTimer(self.limits.idleTimeout)
            self.receive()
        }
    }

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    /// Tears the connection down at once: the handler is cancelled (which cancels its upstream
    /// request) and every pending send fails. Safe to call more than once, from any thread.
    func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        let t = task
        task = nil
        let waiting = Array(pendingSends.values)
        pendingSends = [:]
        lock.unlock()
        t?.cancel()
        waiting.forEach { $0.resume(throwing: GatewayServerError.connectionClosed) }
        nw.cancel()
        onClose(self)
    }

    // MARK: Reading

    private func receive() {
        nw.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty, !self.closing {
                self.parser.feed(data)
                if !self.busy { self.process() }
            }
            // A client that goes away mid-reply has cancelled; stop spending its quota.
            if isComplete || error != nil {
                self.close()
                return
            }
            guard !self.isClosed, !self.closing else { return }
            if self.busy && self.parser.bufferedByteCount > Self.maxBufferedWhileBusy {
                self.readPaused = true
            } else {
                self.receive()
            }
        }
    }

    private func process() {
        while !busy && !closing && !isClosed {
            let request: HTTPRequest?
            do {
                request = try parser.next()
            } catch let e as HTTPWireError {
                reject(status: e.status, message: e.message, headOnly: false)
                return
            } catch {
                reject(status: 400, message: "bad request", headOnly: false)
                return
            }
            if let head = parser.head, !headChecked {
                headChecked = true
                if case .failure(let r) = GatewayServer.admit(head, secret: secret, port: port) {
                    reject(status: r.status, message: r.message, headOnly: head.method == "HEAD")
                    return
                }
                if head.expectsContinue { nw.send(content: HTTPWire.continueResponse, completion: .idempotent) }
            }
            guard let request else {
                armTimerForPartialRequest()
                return
            }
            dispatch(request)
        }
    }

    private func armTimerForPartialRequest() {
        if parser.head != nil {
            headTimerArmed = false
            armTimer(limits.idleTimeout)
        } else if parser.hasPartialRequest {
            // Not re-armed as more bytes trickle in: a head sent a byte at a time still has to
            // finish within the limit.
            if !headTimerArmed {
                headTimerArmed = true
                armTimer(limits.headTimeout)
            }
        } else {
            armTimer(limits.idleTimeout)
        }
    }

    private func armTimer(_ seconds: TimeInterval) {
        timerGeneration += 1
        let generation = timerGeneration
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.timerGeneration == generation, !self.busy else { return }
            self.close()
        }
    }

    // MARK: Dispatch

    private func dispatch(_ request: HTTPRequest) {
        headChecked = false
        headTimerArmed = false
        let admitted: GatewayServer.Admitted
        switch GatewayServer.admit(request.head, secret: secret, port: port) {
        case .failure(let r):
            reject(status: r.status, message: r.message, headOnly: request.method == "HEAD")
            return
        case .success(let a):
            admitted = a
        }
        busy = true
        timerGeneration += 1
        let sink = ConnectionSink(connection: self, request: request.head)
        let gatewayRequest = GatewayRequest(pane: admitted.pane, method: request.method, path: admitted.path,
                                            query: admitted.query, headers: request.headers, body: request.body)
        let handler = self.handler
        let t = Task {
            await handler.handle(gatewayRequest, sink: sink)
            self.queue.async { self.handlerFinished(sink) }
        }
        lock.lock()
        if closed {
            lock.unlock()
            t.cancel()
            return
        }
        task = t
        lock.unlock()
    }

    private func handlerFinished(_ sink: ConnectionSink) {
        lock.lock()
        task = nil
        lock.unlock()
        busy = false
        guard !isClosed, !closing else { return }
        switch sink.outcome {
        case .ended(keepAlive: true):
            process()
            if readPaused && !busy && !closing {
                readPaused = false
                receive()
            }
        case .ended(keepAlive: false), .broken:
            finishAndClose()
        case .notStarted:
            reject(status: 500, message: "no reply", headOnly: false)
        }
    }

    /// Sends a server-made error reply and closes. No further request on this connection is
    /// read: after a framing error there is no telling where the next one starts.
    private func reject(status: Int, message: String, headOnly: Bool) {
        closing = true
        timerGeneration += 1
        nw.send(content: HTTPWire.plainReply(status: status, message: message, headOnly: headOnly),
                completion: .idempotent)
        finishAndClose()
    }

    /// Half-closes after everything queued has gone out, then tears down.
    private func finishAndClose() {
        closing = true
        nw.send(content: nil, contentContext: .finalMessage, isComplete: true,
                completion: .contentProcessed { [weak self] _ in self?.close() })
    }

    // MARK: Writing

    /// Resolves once the bytes are handed to the network stack, so a slow client slows the
    /// handler down instead of growing a queue. Throws once the connection is gone.
    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            lock.lock()
            if closed {
                lock.unlock()
                c.resume(throwing: GatewayServerError.connectionClosed)
                return
            }
            let id = nextSendID
            nextSendID += 1
            pendingSends[id] = c
            lock.unlock()
            nw.send(content: data, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                self.lock.lock()
                let waiting = self.pendingSends.removeValue(forKey: id)
                self.lock.unlock()
                if error == nil {
                    waiting?.resume()
                } else {
                    waiting?.resume(throwing: GatewayServerError.connectionClosed)
                }
            })
        }
    }
}

// MARK: Sink

/// Frames one reply onto its connection: head, then the body chunked (or raw when the handler
/// set Content-Length), then the terminator.
final class ConnectionSink: ResponseSink, @unchecked Sendable {
    enum Outcome: Equatable { case notStarted, ended(keepAlive: Bool), broken }

    private enum Phase { case initial, open(HTTPBodyFraming), ended, broken }

    private let connection: GatewayConnection
    private let request: HTTPRequestHead
    private let lock = NSLock()
    private var phase = Phase.initial
    private var remaining = 0
    private var keepAlive = true

    init(connection: GatewayConnection, request: HTTPRequestHead) {
        self.connection = connection
        self.request = request
    }

    var outcome: Outcome {
        lock.withLock {
            switch phase {
            case .initial: return .notStarted
            case .open, .broken: return .broken
            case .ended: return .ended(keepAlive: keepAlive)
            }
        }
    }

    func head(status: Int, headers: HTTPHeaders) async throws {
        try Task.checkCancellation()
        let prepared = HTTPWire.prepareResponse(status: status, headers: headers, request: request)
        let accepted: Bool = lock.withLock {
            guard case .initial = phase, (200...599).contains(status) else { return false }
            phase = .open(prepared.framing)
            if case .contentLength(let n) = prepared.framing { remaining = n }
            keepAlive = !prepared.close
            return true
        }
        guard accepted else { throw GatewayServerError.invalidResponse }
        try await deliver(HTTPWire.head(status: status, headers: prepared.headers))
    }

    func write(_ data: Data) async throws {
        try Task.checkCancellation()
        let payload: Data? = lock.withLock {
            guard case .open(let framing) = phase else { return nil }
            switch framing {
            case .none:
                return Data()
            case .chunked:
                return HTTPWire.chunk(data)
            case .untilClose:
                return data
            case .contentLength:
                guard data.count <= remaining else {
                    phase = .broken
                    return nil
                }
                remaining -= data.count
                return data
            }
        }
        guard let payload else { throw GatewayServerError.invalidResponse }
        if !payload.isEmpty { try await deliver(payload) }
    }

    func end() async throws {
        let framing: HTTPBodyFraming? = lock.withLock {
            guard case .open(let framing) = phase else { return nil }
            phase = .ended
            switch framing {
            case .contentLength:
                // Fewer bytes than declared leaves the client waiting for the rest; closing is
                // the only honest way out.
                if remaining > 0 { keepAlive = false }
            case .untilClose:
                keepAlive = false
            case .none, .chunked:
                break
            }
            return framing
        }
        guard let framing else { throw GatewayServerError.invalidResponse }
        if case .chunked = framing { try await deliver(HTTPWire.lastChunk) }
    }

    private func deliver(_ data: Data) async throws {
        do {
            try await connection.send(data)
        } catch {
            lock.withLock { phase = .broken }
            throw error
        }
    }
}

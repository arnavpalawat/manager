import Foundation
import XCTest
@testable import ManagerKit

final class URLSessionTransportTests: XCTestCase {
    private var servers: [LoopbackServer] = []
    private var transports: [URLSessionTransport] = []

    override func tearDown() {
        transports.forEach { $0.invalidate() }
        servers.forEach { $0.stop() }
        transports = []
        servers = []
        super.tearDown()
    }

    // MARK: Streaming

    /// URLSession reports the head together with the first body bytes (it does not call the
    /// delegate for a head alone), so the server sends the first event with the head and holds
    /// the rest back until the test has seen each step.
    func testHeadArrivesBeforeTheRestOfTheBodyAndBodyStreamsIncrementally() async throws {
        let headSeen = DispatchSemaphore(value: 0)
        let firstSeen = DispatchSemaphore(value: 0)
        let server = try makeServer { conn in
            guard conn.readRequest() != nil else { return }
            conn.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
            conn.writeChunk("event: a\ndata: 1\n\n")
            guard headSeen.wait(timeout: .now() + 5) == .success else { return }
            conn.writeChunk("event: b\ndata: 2\n\n")
            guard firstSeen.wait(timeout: .now() + 5) == .success else { return }
            conn.writeChunk("event: c\ndata: 3\n\n")
            conn.write("0\r\n\r\n")
        }
        let transport = makeTransport()

        let url = self.url(server)
        let response = try await withTimeout { try await transport.send(OutboundRequest(method: "POST", url: url)) }
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.headers["content-type"], "text/event-stream")
        headSeen.signal()

        let body = response.body
        let chunks = try await withTimeout { () -> [String] in
            var it = body.makeAsyncIterator()
            var out: [String] = []
            while out.joined().count < 36, let next = try await it.next() {
                out.append(String(decoding: next, as: UTF8.self))
            }
            firstSeen.signal()
            while let next = try await it.next() { out.append(String(decoding: next, as: UTF8.self)) }
            return out
        }
        // The first two events may arrive as one chunk or two; the third only after the signal.
        XCTAssertEqual(chunks.joined(), "event: a\ndata: 1\n\nevent: b\ndata: 2\n\nevent: c\ndata: 3\n\n")
        XCTAssertEqual(chunks.last, "event: c\ndata: 3\n\n")
        XCTAssertEqual(transport.activeTaskCount, 0)
    }

    func testStatusAndHeadersArePreservedIncludingRepeatedNames() async throws {
        let server = try makeServer { conn in
            guard conn.readRequest() != nil else { return }
            conn.write("HTTP/1.1 429 Too Many Requests\r\nRetry-After: 30\r\nX-Dup: a\r\nX-Dup: b\r\n"
                       + "anthropic-ratelimit-unified-status: rejected\r\nContent-Length: 5\r\n"
                       + "Connection: close\r\n\r\nlimit")
        }
        let transport = makeTransport()

        let url = self.url(server)
        let response = try await withTimeout { try await transport.send(OutboundRequest(method: "POST", url: url)) }
        let body = try await withTimeout { try await response.collect() }

        XCTAssertEqual(response.status, 429)
        XCTAssertEqual(response.headers["retry-after"], "30")
        XCTAssertEqual(response.headers["Anthropic-Ratelimit-Unified-Status"], "rejected")
        // URLSession exposes headers as a dictionary, so repeated names arrive joined.
        XCTAssertEqual(response.headers.values("x-dup"), ["a, b"])
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "limit")
    }

    func testRequestMethodHeadersAndBodyArriveIntact() async throws {
        let replied = expectation(description: "request received")
        let server = try makeServer { conn in
            guard conn.readRequest() != nil else { return }
            conn.write("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
            replied.fulfill()
        }
        let transport = makeTransport()
        let body = Data(0...255) + Data("{\"model\":\"claude\"}".utf8)
        let headers = HTTPHeaders([
            ("x-api-key", "sk-test-key"),
            ("anthropic-version", "2023-06-01"),
            ("content-type", "application/json"),
            ("Host", "evil.example"),
            ("Content-Length", "1"),
            ("Connection", "upgrade"),
            ("Accept-Encoding", "identity"),
            ("Transfer-Encoding", "chunked"),
        ])
        let url = URL(string: "http://127.0.0.1:\(server.port)/v1/messages?beta=true")!

        let response = try await withTimeout {
            try await transport.send(OutboundRequest(method: "PUT", url: url, headers: headers, body: body))
        }
        await fulfillment(of: [replied], timeout: 5)

        XCTAssertEqual(response.status, 204)
        let got = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(got.method, "PUT")
        XCTAssertEqual(got.target, "/v1/messages?beta=true")
        XCTAssertEqual(got.body, body)
        XCTAssertEqual(got.header("x-api-key"), "sk-test-key")
        XCTAssertEqual(got.header("anthropic-version"), "2023-06-01")
        XCTAssertEqual(got.header("content-type"), "application/json")
        XCTAssertEqual(got.header("host"), "127.0.0.1:\(server.port)")
        XCTAssertEqual(got.header("content-length"), "\(body.count)")
        XCTAssertNil(got.header("transfer-encoding"))
        XCTAssertNotEqual(got.header("connection"), "upgrade")
        XCTAssertNotEqual(got.header("accept-encoding"), "identity")
    }

    // MARK: Redirects and encodings

    func testRedirectIsReturnedAsIsAndNeverFollowed() async throws {
        let server = try makeServer { conn in
            guard conn.readRequest() != nil else { return }
            conn.write("HTTP/1.1 307 Temporary Redirect\r\nLocation: /stolen\r\nContent-Length: 4\r\n"
                       + "Connection: close\r\n\r\nmove")
        }
        let transport = makeTransport()
        let headers = HTTPHeaders([("authorization", "Bearer secret-token")])

        let response = try await withTimeout {
            try await transport.send(OutboundRequest(method: "POST", url: self.url(server), headers: headers))
        }
        let body = try await withTimeout { try await response.collect() }
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(response.status, 307)
        XCTAssertEqual(response.headers["location"], "/stolen")
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "move")
        XCTAssertEqual(server.requests.map(\.target), ["/v1/messages"])
    }

    func testGzipReplyIsDecodedWhileContentEncodingHeaderMayRemain() async throws {
        let plain = Data(String(repeating: "event: ping\ndata: {}\n\n", count: 40).utf8)
        let compressed = try gzip(plain)
        XCTAssertLessThan(compressed.count, plain.count)
        let server = try makeServer { conn in
            guard conn.readRequest() != nil else { return }
            conn.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Encoding: gzip\r\n"
                       + "Content-Length: \(compressed.count)\r\nConnection: close\r\n\r\n")
            conn.write(compressed)
        }
        let transport = makeTransport()

        let url = self.url(server)
        let response = try await withTimeout { try await transport.send(OutboundRequest(method: "POST", url: url)) }
        let body = try await withTimeout { try await response.collect() }

        XCTAssertEqual(body, plain)
        // The head still describes the wire encoding; callers must not relay it with decoded bytes.
        if let encoding = response.headers["content-encoding"] { XCTAssertEqual(encoding, "gzip") }
    }

    // MARK: Cancellation

    func testCancellingTheIteratingTaskClosesTheUpstreamConnection() async throws {
        let closed = expectation(description: "server saw the connection close")
        let server = try makeServer(streamingUntilClosed: closed)
        let transport = makeTransport()
        let gotFirst = expectation(description: "first chunk")
        let url = self.url(server)

        let reader = Task {
            let response = try await transport.send(OutboundRequest(method: "POST", url: url))
            var it = response.body.makeAsyncIterator()
            _ = try await it.next()
            gotFirst.fulfill()
            while try await it.next() != nil {}
        }
        await fulfillment(of: [gotFirst], timeout: 5)
        reader.cancel()
        await fulfillment(of: [closed], timeout: 5)
        try await waitUntil { transport.activeTaskCount == 0 }
    }

    func testDroppingTheBodyStreamClosesTheUpstreamConnection() async throws {
        let closed = expectation(description: "server saw the connection close")
        let server = try makeServer(streamingUntilClosed: closed)
        let transport = makeTransport()

        let first = try await withTimeout { try await Self.readFirstChunkThenDrop(transport, url: self.url(server)) }
        XCTAssertFalse(first.isEmpty)
        await fulfillment(of: [closed], timeout: 5)
        try await waitUntil { transport.activeTaskCount == 0 }
    }

    func testCancellingBeforeTheHeadArrivesThrowsCancellationAndClosesTheConnection() async throws {
        let received = expectation(description: "request received")
        let closed = expectation(description: "server saw the connection close")
        let server = try makeServer { conn in
            guard conn.readRequest() != nil else { return }
            received.fulfill()
            if conn.waitForPeerClose(timeout: 10) { closed.fulfill() }
        }
        let transport = makeTransport()
        let url = self.url(server)

        let sender = Task { try await transport.send(OutboundRequest(method: "POST", url: url)) }
        await fulfillment(of: [received], timeout: 5)
        sender.cancel()
        do {
            _ = try await sender.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "got \(error)")
        }
        await fulfillment(of: [closed], timeout: 5)
        XCTAssertEqual(transport.activeTaskCount, 0)
    }

    func testInvalidateFailsRequestsInFlightAndRefusesNewOnes() async throws {
        let received = expectation(description: "request received")
        let server = try makeServer { conn in
            guard conn.readRequest() != nil else { return }
            received.fulfill()
            _ = conn.waitForPeerClose(timeout: 10)
        }
        let transport = makeTransport()
        let url = self.url(server)

        let sender = Task { try await transport.send(OutboundRequest(method: "POST", url: url)) }
        await fulfillment(of: [received], timeout: 5)
        transport.invalidate()

        do {
            _ = try await sender.value
            XCTFail("expected invalidation")
        } catch {
            XCTAssertEqual(error as? TransportError, .invalidated)
        }
        await assertThrows(.invalidated) { try await transport.send(OutboundRequest(method: "POST", url: url)) }
        XCTAssertEqual(transport.activeTaskCount, 0)
    }

    // MARK: Failures

    func testConnectionRefusedThrowsAnErrorThatNamesNoSecret() async throws {
        let server = try LoopbackServer { _ in }
        let port = server.port
        server.stop()
        let transport = makeTransport()
        let url = URL(string: "http://127.0.0.1:\(port)/v1beta/models?key=SECRET-QUERY-KEY")!
        let headers = HTTPHeaders([("x-api-key", "SECRET-HEADER-KEY")])

        do {
            _ = try await withTimeout {
                try await transport.send(OutboundRequest(method: "POST", url: url, headers: headers))
            }
            XCTFail("expected a connection error")
        } catch {
            XCTAssertEqual(error as? TransportError, .network(code: URLError.cannotConnectToHost.rawValue))
            for text in [String(describing: error), String(reflecting: error), error.localizedDescription] {
                XCTAssertFalse(text.contains("SECRET"), text)
                XCTAssertFalse(text.contains("127.0.0.1"), text)
            }
        }
        XCTAssertEqual(transport.activeTaskCount, 0)
    }

    func testRejectsDisallowedURLsBeforeAnyConnection() async throws {
        let server = try makeServer { _ in }
        let port = server.port
        let production = URLSessionTransport(allowedHosts: URLSessionTransport.productionAllowedHosts)
        transports.append(production)
        let loopback = makeTransport()

        for raw in ["http://127.0.0.1:\(port)/", "https://127.0.0.1:\(port)/", "http://api.anthropic.com/v1/messages",
                    "https://evil.example/v1/messages", "https://api.anthropic.com.evil.example/",
                    "https://api.anthropic.com:8443/v1/messages", "https://user@api.anthropic.com/",
                    "https://api.anthropic.com@evil.example/", "https://api.anthropic.com./v1/messages",
                    "ftp://api.anthropic.com/", "file:///etc/passwd"] {
            await assertThrows(.disallowedURL, raw) {
                try await production.send(OutboundRequest(method: "POST", url: URL(string: raw)!))
            }
        }
        for raw in ["http://localhost:\(port)/", "https://127.0.0.1:\(port)/", "http://user:pw@127.0.0.1:\(port)/",
                    "ftp://127.0.0.1:\(port)/", "http://127.0.0.2:\(port)/"] {
            await assertThrows(.disallowedURL, raw) {
                try await loopback.send(OutboundRequest(method: "POST", url: URL(string: raw)!))
            }
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(server.connectionCount, 0)
        XCTAssertEqual(production.activeTaskCount, 0)
        XCTAssertEqual(loopback.activeTaskCount, 0)
    }

    func testAllowListMatchesProductionHostsExactlyIgnoringCase() throws {
        let production = URLSessionTransport(allowedHosts: URLSessionTransport.productionAllowedHosts)
        transports.append(production)
        for host in URLSessionTransport.productionAllowedHosts {
            XCTAssertTrue(production.isAllowed(URL(string: "https://\(host)/v1/x")!), host)
            XCTAssertTrue(production.isAllowed(URL(string: "https://\(host):443/v1/x")!), host)
        }
        XCTAssertTrue(production.isAllowed(URL(string: "HTTPS://API.Anthropic.com/v1/messages")!))
        XCTAssertFalse(production.isAllowed(URL(string: "https://anthropic.com/")!))
        XCTAssertFalse(production.isAllowed(URL(string: "https://openai.com/")!))
        XCTAssertFalse(production.isAllowed(URL(string: "https://xapi.anthropic.com/")!))
    }

    func testRejectsInvalidMethodsAndHeaderInjectionWithoutEchoingValues() async throws {
        let server = try makeServer { _ in }
        let transport = makeTransport()
        let url = self.url(server)

        for method in ["CONNECT", "TRACE", "post", "GET\r\nX: y", ""] {
            await assertThrows(.invalidRequest, method) {
                try await transport.send(OutboundRequest(method: method, url: url))
            }
        }
        let hostile = [("x-api-key", "SECRET-VALUE\r\nX-Evil: 1"), ("bad name", "SECRET-VALUE"),
                       ("x-api-key", "SECRET-VALUE\0"), ("", "SECRET-VALUE")]
        for (name, value) in hostile {
            do {
                let request = OutboundRequest(method: "POST", url: url, headers: HTTPHeaders([(name, value)]))
                _ = try await transport.send(request)
                XCTFail("expected rejection of \(name.debugDescription)")
            } catch {
                XCTAssertEqual(error as? TransportError, .invalidRequest)
                XCTAssertFalse(String(describing: error).contains("SECRET"))
            }
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(server.connectionCount, 0)
    }

    // MARK: Configuration and conversion

    func testSessionKeepsNoCookiesCacheOrCredentialsAndAllowsLongIdleReplies() {
        let transport = makeTransport()
        let c = transport.sessionConfiguration
        XCTAssertFalse(c.httpShouldSetCookies)
        XCTAssertEqual(c.httpCookieAcceptPolicy, .never)
        XCTAssertNil(c.httpCookieStorage)
        XCTAssertNil(c.urlCache)
        XCTAssertNil(c.urlCredentialStorage)
        XCTAssertFalse(c.waitsForConnectivity)
        XCTAssertEqual(c.timeoutIntervalForRequest, 600)
        XCTAssertGreaterThanOrEqual(c.timeoutIntervalForResource, 3 * 60 * 60)
        XCTAssertEqual(c.httpMaximumConnectionsPerHost, 16)
    }

    func testUpstreamHeadersThatCannotBeWrittenBackAreDropped() throws {
        let url = URL(string: "https://api.anthropic.com/v1/messages")!
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "content-type": "text/event-stream",
            "x-split": "a\r\nSet-Cookie: injected",
            "bad name": "v",
            "request-id": "req_1",
        ]))
        let headers = URLSessionTransport.headers(from: response)
        XCTAssertEqual(headers["content-type"], "text/event-stream")
        XCTAssertEqual(headers["request-id"], "req_1")
        XCTAssertNil(headers["x-split"])
        XCTAssertNil(headers["bad name"])
        XCTAssertTrue(headers.fields.allSatisfy {
            HTTPHeaders.isValidName($0.name) && HTTPHeaders.isValidValue($0.value)
        })
    }

    // MARK: Helpers

    private func makeServer(_ handler: @escaping @Sendable (LoopbackConnection) -> Void) throws -> LoopbackServer {
        let server = try LoopbackServer(handler: handler)
        servers.append(server)
        return server
    }

    /// A server that streams SSE chunks forever and fulfils `closed` once the client hangs up.
    private func makeServer(streamingUntilClosed closed: XCTestExpectation) throws -> LoopbackServer {
        try makeServer { conn in
            guard conn.readRequest() != nil else { return }
            conn.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
            conn.writeChunk("event: ping\ndata: {}\n\n")
            if conn.waitForPeerClose(timeout: 10) { closed.fulfill() }
        }
    }

    private func makeTransport() -> URLSessionTransport {
        let transport = URLSessionTransport(allowedHosts: [], allowsLoopbackHTTP: true)
        transports.append(transport)
        return transport
    }

    private func url(_ server: LoopbackServer, _ path: String = "/v1/messages") -> URL {
        URL(string: "http://127.0.0.1:\(server.port)\(path)")!
    }

    /// Reads one chunk and returns, so the response and its body stream go out of scope.
    private static func readFirstChunkThenDrop(_ transport: URLSessionTransport, url: URL) async throws -> Data {
        let response = try await transport.send(OutboundRequest(method: "POST", url: url))
        for try await chunk in response.body { return chunk }
        return Data()
    }

    private func assertThrows<T>(_ expected: TransportError, _ label: String = "",
                                 _ op: () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await op()
            XCTFail("expected \(expected) for \(label)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? TransportError, expected, label, file: file, line: line)
        }
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("condition not met in time") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private struct Timeout: Error {}

    /// Fails instead of hanging the suite when a reply never comes.
    private func withTimeout<T: Sendable>(_ seconds: Double = 10,
                                          _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await op() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw Timeout()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// A gzip member (RFC 1952) around the raw DEFLATE stream Foundation produces.
    private func gzip(_ data: Data) throws -> Data {
        let deflated = try (data as NSData).compressed(using: .zlib) as Data
        var out = Data([0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0x03])
        out.append(deflated)
        for value in [crc32(data), UInt32(truncatingIfNeeded: data.count)] {
            withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
        }
        return out
    }

    private func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (0xEDB8_8320 & (0 &- (crc & 1))) }
        }
        return ~crc
    }
}

// MARK: Loopback server

/// One request as the loopback server read it off the socket.
struct LoopbackRequest: Sendable {
    var method: String
    var target: String
    var headers: [(String, String)]
    var body: Data

    func header(_ name: String) -> String? {
        headers.first { $0.0.caseInsensitiveCompare(name) == .orderedSame }?.1
    }
}

/// A tiny HTTP/1.1 server on 127.0.0.1 with an ephemeral port. Each connection runs the
/// test's scripted handler on its own thread, so handlers may block.
final class LoopbackServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let handler: @Sendable (LoopbackConnection) -> Void
    private let lock = NSLock()
    private var stopped = false
    private var connections = 0
    private var received: [LoopbackRequest] = []
    private let exited = DispatchSemaphore(value: 0)

    init(handler: @escaping @Sendable (LoopbackConnection) -> Void) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                bind(fd, sp, len) == 0 && listen(fd, 16) == 0 && getsockname(fd, sp, &len) == 0
            }
        }
        guard ok else {
            close(fd)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        port = UInt16(bigEndian: addr.sin_port)
        listenFD = fd
        self.handler = handler
        Thread { [self] in acceptLoop() }.start()
    }

    var connectionCount: Int { locked { connections } }
    var requests: [LoopbackRequest] { locked { received } }

    func record(_ request: LoopbackRequest) { locked { received.append(request) } }

    /// Stops accepting and closes the listening socket. Idempotent.
    func stop() {
        let first: Bool = locked {
            defer { stopped = true }
            return !stopped
        }
        if first { exited.wait() }
    }

    private func acceptLoop() {
        defer {
            close(listenFD)
            exited.signal()
        }
        while !locked({ stopped }) {
            var p = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, 50) > 0 else { continue }
            let c = accept(listenFD, nil, nil)
            guard c >= 0 else { continue }
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            locked { connections += 1 }
            let conn = LoopbackConnection(fd: c, server: self)
            let handler = self.handler
            Thread {
                handler(conn)
                conn.close()
            }.start()
        }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

/// One accepted socket. Used only from its handler thread.
final class LoopbackConnection: @unchecked Sendable {
    private let fd: Int32
    private weak var server: LoopbackServer?
    private var buffer = Data()
    private var isClosed = false

    init(fd: Int32, server: LoopbackServer) {
        self.fd = fd
        self.server = server
    }

    /// Reads one request head and its Content-Length body, records it, and returns it.
    func readRequest(timeout: TimeInterval = 5) -> LoopbackRequest? {
        let deadline = Date().addingTimeInterval(timeout)
        let separator = Data("\r\n\r\n".utf8)
        while buffer.range(of: separator) == nil {
            guard let more = readSome(until: deadline) else { return nil }
            buffer.append(more)
        }
        let end = buffer.range(of: separator)!
        let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
        buffer = Data(buffer[end.upperBound...])
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ").map(String.init)
        guard requestLine.count == 3 else { return nil }
        let headers: [(String, String)] = lines.compactMap { line in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            return (String(line[..<colon]), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        var request = LoopbackRequest(method: requestLine[0], target: requestLine[1], headers: headers, body: Data())
        let length = request.header("content-length").flatMap(Int.init) ?? 0
        while buffer.count < length {
            guard let more = readSome(until: deadline) else { return nil }
            buffer.append(more)
        }
        request.body = Data(buffer.prefix(length))
        buffer = Data(buffer.dropFirst(length))
        server?.record(request)
        return request
    }

    @discardableResult
    func write(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base + offset, raw.count - offset)
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
    }

    @discardableResult
    func write(_ text: String) -> Bool { write(Data(text.utf8)) }

    @discardableResult
    func writeChunk(_ text: String) -> Bool {
        let bytes = Data(text.utf8)
        return write(String(bytes.count, radix: 16) + "\r\n") && write(bytes) && write("\r\n")
    }

    /// True once the client closes its side, false if it is still open after `timeout`.
    func waitForPeerClose(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var scratch = [UInt8](repeating: 0, count: 4096)
        while Date() < deadline {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, 100) > 0 else { continue }
            if Darwin.read(fd, &scratch, scratch.count) <= 0 { return true }
        }
        return false
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        Darwin.close(fd)
    }

    private func readSome(until deadline: Date) -> Data? {
        let ms = Int32(max(0, deadline.timeIntervalSinceNow) * 1000)
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&p, 1, ms) > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 65_536)
        let n = Darwin.read(fd, &bytes, bytes.count)
        return n > 0 ? Data(bytes[0..<n]) : nil
    }
}

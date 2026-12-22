import Darwin
import XCTest
@testable import ManagerKit

final class GatewayServerTests: XCTestCase {
    private var servers: [GatewayServer] = []
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 10
        session = URLSession(configuration: config)
    }

    override func tearDown() {
        servers.forEach { $0.stop() }
        servers = []
        session.invalidateAndCancel()
        session = nil
        super.tearDown()
    }

    // MARK: Helpers

    private func startServer(_ handler: RecordingHandler, limits: GatewayServer.Limits = .init(),
                             secret: String = GatewayServer.makeSecret()) throws -> (GatewayServer, UInt16) {
        let server = GatewayServer(handler: handler, secret: secret, limits: limits)
        servers.append(server)
        return (server, try server.start())
    }

    private func url(_ server: GatewayServer, pane: UUID = UUID(), _ rest: String) throws -> URL {
        try XCTUnwrap(URL(string: try XCTUnwrap(server.baseURL(for: pane)) + rest))
    }

    private func prefix(_ server: GatewayServer, pane: UUID) throws -> String {
        let base = try XCTUnwrap(server.baseURL(for: pane))
        return String(base.dropFirst("http://127.0.0.1:\(server.port ?? 0)".count))
    }

    private func statusLine(_ data: Data) -> String {
        String(String(decoding: data, as: UTF8.self).split(separator: "\r\n").first ?? "")
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(10_000)
        }
        return condition()
    }

    // MARK: Admission

    func testAuthenticatedRequestReachesHandlerIntact() async throws {
        let handler = RecordingHandler { _, sink in
            try? await sink.send(GatewayReply(status: 201, headers: HTTPHeaders([("content-type", "application/json"),
                                                                                  ("content-length", "11")]),
                                              body: Data("{\"ok\":true}".utf8)))
        }
        let (server, _) = try startServer(handler)
        let pane = UUID()
        var req = URLRequest(url: try url(server, pane: pane, "/v1/messages?beta=true&x=%2F"))
        req.httpMethod = "POST"
        req.setValue("abc", forHTTPHeaderField: "x-test")
        let body = Data((0..<100_000).map { UInt8($0 % 256) })
        req.httpBody = body
        let (data, response) = try await session.data(for: req)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 201)
        XCTAssertEqual(data, Data("{\"ok\":true}".utf8))
        let got = try XCTUnwrap(handler.requests.first)
        XCTAssertEqual(handler.requests.count, 1)
        XCTAssertEqual(got.pane, pane)
        XCTAssertEqual(got.method, "POST")
        XCTAssertEqual(got.path, "/v1/messages")
        XCTAssertEqual(got.query, "beta=true&x=%2F")
        XCTAssertEqual(got.headers["x-test"], "abc")
        XCTAssertEqual(got.body, body)
    }

    func testLowercasePaneUUIDAndLocalhostHostAreAccepted() throws {
        let handler = RecordingHandler()
        let secret = GatewayServer.makeSecret()
        let (_, port) = try startServer(handler, secret: secret)
        let pane = UUID()
        let client = try RawClient(port: port)
        client.send("GET /p/\(pane.uuidString.lowercased())/\(secret)/v1/models HTTP/1.1\r\n"
            + "Host: localhost:\(port)\r\n\r\n")
        let reply = client.read(until: { String(decoding: $0, as: UTF8.self).hasSuffix("0\r\n\r\n") })
        XCTAssertEqual(statusLine(reply), "HTTP/1.1 200 OK")
        XCTAssertEqual(handler.requests.first?.pane, pane)
        XCTAssertNil(handler.requests.first?.query)
    }

    func testRejectedRequestsNeverReachTheHandler() throws {
        let handler = RecordingHandler()
        let secret = GatewayServer.makeSecret()
        let (server, port) = try startServer(handler, secret: secret)
        let pane = UUID().uuidString
        let host = "Host: 127.0.0.1:\(port)\r\n"
        let wrongSecret = String(secret.dropLast()) + (secret.hasSuffix("A") ? "B" : "A")
        let cases: [(String, String)] = [
            ("GET /p/\(pane)/\(wrongSecret)/v1/messages HTTP/1.1\r\n\(host)\r\n", "404"),
            ("GET /p/\(pane)/\(secret)x/v1/messages HTTP/1.1\r\n\(host)\r\n", "404"),
            ("GET /p/\(pane)/\(secret.dropLast())/v1/messages HTTP/1.1\r\n\(host)\r\n", "404"),
            ("GET /p/\(pane)//v1/messages HTTP/1.1\r\n\(host)\r\n", "404"),
            ("GET /p/not-a-uuid/\(secret)/v1/messages HTTP/1.1\r\n\(host)\r\n", "404"),
            ("GET /p/\(pane.dropLast())/\(secret)/v1/messages HTTP/1.1\r\n\(host)\r\n", "404"),
            ("GET /v1/messages HTTP/1.1\r\n\(host)\r\n", "404"),
            ("GET /p/\(pane) HTTP/1.1\r\n\(host)\r\n", "404"),
            ("GET /p/\(pane)/\(secret)/v1/messages HTTP/1.1\r\nHost: evil.example:\(port)\r\n\r\n", "400"),
            ("GET /p/\(pane)/\(secret)/v1/messages HTTP/1.1\r\nHost: 127.0.0.1:\(port &+ 1)\r\n\r\n", "400"),
            ("GET /p/\(pane)/\(secret)/v1/messages HTTP/1.0\r\n\r\n", "400"),
            ("GET /p/\(pane)/\(secret)/v1/messages HTTP/1.1\r\n\(host)Origin: http://evil.example\r\n\r\n", "403"),
            ("GET /p/\(pane)/\(secret)/v1/messages HTTP/1.1\r\n\(host)Origin: null\r\n\r\n", "403"),
            ("GET /p/\(pane)/\(secret) HTTP/1.1\r\n\(host)\r\n", "400"),
            ("GET /p/\(pane)/\(secret)?q=1 HTTP/1.1\r\n\(host)\r\n", "400"),
            ("GET /p/\(pane)/\(secret)/v1/../admin HTTP/1.1\r\n\(host)\r\n", "400"),
            ("GET /p/\(pane)/\(secret)/v1/./messages HTTP/1.1\r\n\(host)\r\n", "400"),
            ("GET /p/\(pane)/\(secret)/v1//messages HTTP/1.1\r\n\(host)\r\n", "400"),
            ("GET /p/\(pane)/\(secret)/v1\\messages HTTP/1.1\r\n\(host)\r\n", "400"),
            ("GET /p/\(pane)/\(secret)/v1%2fmessages HTTP/1.1\r\n\(host)\r\n", "400"),
            ("GET /p/\(pane)/\(secret)/v1/%2E%2E/x HTTP/1.1\r\n\(host)\r\n", "400"),
            ("GET /p/\(pane)/\(secret)/v1/messages HTTP/1.1\r\n\r\n", "400"),
            ("TRACE /p/\(pane)/\(secret)/v1/messages HTTP/1.1\r\n\(host)\r\n", "501"),
            ("POST /p/\(pane)/\(secret)/v1/messages HTTP/1.1\r\n\(host)Content-Length: 3\r\n"
                + "Transfer-Encoding: chunked\r\n\r\n", "400"),
            ("GET /p/\(pane)/\(secret)/v1/messages HTTP/3.0\r\n\(host)\r\n", "505"),
        ]
        for (wire, status) in cases {
            let client = try RawClient(port: port)
            client.send(wire)
            let reply = client.readToEnd()
            XCTAssertTrue(statusLine(reply.data).hasPrefix("HTTP/1.1 \(status) "), "\(status) for \(wire.prefix(60))")
            XCTAssertTrue(reply.closed, "connection closed after \(status)")
            XCTAssertFalse(String(decoding: reply.data, as: UTF8.self).contains(secret))
        }
        XCTAssertTrue(handler.requests.isEmpty)
        XCTAssertNotNil(server.port)
    }

    func testUnauthenticatedRequestIsRejectedBeforeItsBodyIsRead() throws {
        let handler = RecordingHandler()
        let (_, port) = try startServer(handler)
        let client = try RawClient(port: port)
        client.send("POST /p/\(UUID().uuidString)/wrong-secret-wrong-secret/v1/messages HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(port)\r\nContent-Length: 60000000\r\n\r\n")
        let reply = client.readToEnd()
        XCTAssertEqual(statusLine(reply.data), "HTTP/1.1 404 Not Found")
        XCTAssertTrue(reply.closed)
        XCTAssertTrue(handler.requests.isEmpty)
    }

    func testURLSessionRequestsWithWrongSecretOrOriginNeverReachTheHandler() async throws {
        let handler = RecordingHandler()
        let (server, port) = try startServer(handler)
        let pane = UUID()
        let wrong = GatewayServer.makeSecret()
        let bad = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/p/\(pane.uuidString)/\(wrong)/v1/messages"))
        let (_, r1) = try await session.data(from: bad)
        XCTAssertEqual((r1 as? HTTPURLResponse)?.statusCode, 404)
        var req = URLRequest(url: try url(server, pane: pane, "/v1/messages"))
        req.setValue("https://example.com", forHTTPHeaderField: "Origin")
        let (_, r2) = try await session.data(for: req)
        XCTAssertEqual((r2 as? HTTPURLResponse)?.statusCode, 403)
        XCTAssertTrue(handler.requests.isEmpty)
    }

    func testAdmitSplitsPathAndQueryAtTheFirstQuestionMark() {
        let secret = GatewayServer.makeSecret()
        let pane = UUID()
        let head = HTTPRequestHead(method: "POST", target: "/p/\(pane.uuidString)/\(secret)/v1/messages?a=1?b=2",
                                   headers: HTTPHeaders([("Host", "127.0.0.1:80")]))
        XCTAssertEqual(GatewayServer.admit(head, secret: secret, port: 80),
                       .success(.init(pane: pane, path: "/v1/messages", query: "a=1?b=2")))
        var bare = head
        bare.target = "/p/\(pane.uuidString)/\(secret)/v1/messages?"
        XCTAssertEqual(GatewayServer.admit(bare, secret: secret, port: 80),
                       .success(.init(pane: pane, path: "/v1/messages", query: nil)))
        XCTAssertEqual(try? GatewayServer.admit(head, secret: "", port: 80).get(), nil)
    }

    func testConstantTimeCompareMatchesOnlyIdenticalSecrets() {
        XCTAssertTrue(GatewayServer.constantTimeEqual("abc", "abc"))
        XCTAssertFalse(GatewayServer.constantTimeEqual("abd", "abc"))
        XCTAssertFalse(GatewayServer.constantTimeEqual("ab", "abc"))
        XCTAssertFalse(GatewayServer.constantTimeEqual("abcd", "abc"))
        XCTAssertFalse(GatewayServer.constantTimeEqual("abc\u{0}", "abc"))
        XCTAssertFalse(GatewayServer.constantTimeEqual("", ""))
    }

    // MARK: Replies

    func testStreamedReplyArrivesIncrementally() async throws {
        let gate = Flag(false)
        let sawGateBeforeSecond = Flag(false)
        let handler = RecordingHandler { _, sink in
            do {
                try await sink.head(status: 200, headers: HTTPHeaders([("content-type", "text/event-stream")]))
                try await sink.write(Data("event: first\ndata: 1\n\n".utf8))
                let deadline = Date().addingTimeInterval(5)
                while !gate.value && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
                sawGateBeforeSecond.value = gate.value
                try await sink.write(Data("event: second\ndata: 2\n\n".utf8))
                try await sink.end()
            } catch {}
        }
        let (server, _) = try startServer(handler)
        let (bytes, response) = try await session.bytes(from: try url(server, "/v1/messages"))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        var received = Data()
        for try await byte in bytes {
            received.append(byte)
            if String(decoding: received, as: UTF8.self).hasSuffix("data: 1\n\n") { gate.value = true }
        }
        XCTAssertEqual(String(decoding: received, as: UTF8.self), "event: first\ndata: 1\n\nevent: second\ndata: 2\n\n")
        XCTAssertTrue(sawGateBeforeSecond.value, "the first event reached the client before the second was written")
    }

    func testHeadRequestGetsHeadersButNoBody() async throws {
        let handler = RecordingHandler { req, sink in
            try? await sink.send(GatewayReply(status: 200, headers: HTTPHeaders([("x-kind", req.method)]),
                                              body: Data("body for \(req.method)".utf8)))
        }
        let (server, port) = try startServer(handler)
        var req = URLRequest(url: try url(server, "/v1/models"))
        req.httpMethod = "HEAD"
        let (data, response) = try await session.data(for: req)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "x-kind"), "HEAD")
        XCTAssertTrue(data.isEmpty)

        // On the wire: a HEAD reply followed directly by the next reply on the same connection.
        let p = try prefix(server, pane: UUID())
        let client = try RawClient(port: port)
        client.send("HEAD \(p)/a HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\nGET \(p)/b HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(port)\r\n\r\n")
        let wire = String(decoding: client.read(until: { String(decoding: $0, as: UTF8.self).hasSuffix("0\r\n\r\n") }),
                          as: UTF8.self)
        XCTAssertEqual(wire, "HTTP/1.1 200 OK\r\nx-kind: HEAD\r\n\r\n"
            + "HTTP/1.1 200 OK\r\nx-kind: GET\r\ntransfer-encoding: chunked\r\n\r\nc\r\nbody for GET\r\n0\r\n\r\n")
    }

    func testKeepAliveServesSequentialRequestsOnOneConnection() async throws {
        let handler = RecordingHandler()
        let (server, port) = try startServer(handler)
        let pane = UUID()
        for path in ["/one", "/two"] {
            let (data, _) = try await session.data(from: try url(server, pane: pane, path))
            XCTAssertEqual(String(decoding: data, as: UTF8.self), "ok \(path)")
        }
        XCTAssertEqual(server.acceptedCount, 1)

        let p = try prefix(server, pane: pane)
        let client = try RawClient(port: port)
        for path in ["/three", "/four"] {
            client.send("GET \(p)\(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
            let reply = String(decoding: client.read(until: { String(decoding: $0, as: UTF8.self).hasSuffix("0\r\n\r\n") }),
                               as: UTF8.self)
            XCTAssertTrue(reply.contains("ok \(path)"))
            XCTAssertFalse(reply.contains("connection: close"))
        }
        XCTAssertEqual(handler.requests.map(\.path), ["/one", "/two", "/three", "/four"])
    }

    func testConnectionCloseAndHTTP10RequestsCloseAfterTheReply() throws {
        let handler = RecordingHandler()
        let (server, port) = try startServer(handler)
        let p = try prefix(server, pane: UUID())
        let client = try RawClient(port: port)
        client.send("GET \(p)/a HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n")
        let reply = client.readToEnd()
        XCTAssertTrue(reply.closed)
        XCTAssertTrue(String(decoding: reply.data, as: UTF8.self).contains("connection: close\r\n"))

        let old = try RawClient(port: port)
        old.send("GET \(p)/b HTTP/1.0\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
        let oldReply = old.readToEnd()
        XCTAssertTrue(oldReply.closed)
        let text = String(decoding: oldReply.data, as: UTF8.self)
        XCTAssertFalse(text.contains("transfer-encoding"))
        XCTAssertTrue(text.hasSuffix("\r\n\r\nok /b"))
    }

    func testExpectContinueIsAnsweredBeforeTheBodyIsSent() throws {
        let handler = RecordingHandler()
        let (server, port) = try startServer(handler)
        let p = try prefix(server, pane: UUID())
        let client = try RawClient(port: port)
        client.send("POST \(p)/v1/messages HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nExpect: 100-continue\r\n"
            + "Content-Length: 5\r\n\r\n")
        let interim = client.read(until: { String(decoding: $0, as: UTF8.self).hasSuffix("\r\n\r\n") })
        XCTAssertEqual(String(decoding: interim, as: UTF8.self), "HTTP/1.1 100 Continue\r\n\r\n")
        XCTAssertTrue(handler.requests.isEmpty)
        client.send("hello")
        let reply = client.read(until: { String(decoding: $0, as: UTF8.self).hasSuffix("0\r\n\r\n") })
        XCTAssertEqual(statusLine(reply), "HTTP/1.1 200 OK")
        XCTAssertEqual(handler.requests.first?.body, Data("hello".utf8))
    }

    func testHandlerThatNeverRepliesGets500AndAShortContentLengthClosesTheConnection() throws {
        let handler = RecordingHandler { req, sink in
            if req.path == "/short" {
                try? await sink.head(status: 200, headers: HTTPHeaders([("content-length", "10")]))
                try? await sink.write(Data("abc".utf8))
                try? await sink.end()
            }
        }
        let (server, port) = try startServer(handler)
        let p = try prefix(server, pane: UUID())
        let silent = try RawClient(port: port)
        silent.send("GET \(p)/silent HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
        let r1 = silent.readToEnd()
        XCTAssertEqual(statusLine(r1.data), "HTTP/1.1 500 Internal Server Error")
        XCTAssertTrue(r1.closed)

        let short = try RawClient(port: port)
        short.send("GET \(p)/short HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
        let r2 = short.readToEnd()
        XCTAssertTrue(r2.closed)
        XCTAssertTrue(String(decoding: r2.data, as: UTF8.self).hasSuffix("\r\n\r\nabc"))
    }

    func testSinkRejectsOutOfOrderCallsAndOverlongBodies() async throws {
        let errors = Flag<[String]>([])
        let handler = RecordingHandler { _, sink in
            do { try await sink.write(Data("x".utf8)) } catch { errors.value.append("write-before-head") }
            do { try await sink.head(status: 101, headers: HTTPHeaders()) } catch { errors.value.append("bad-status") }
            try? await sink.head(status: 200, headers: HTTPHeaders([("content-length", "2")]))
            do { try await sink.head(status: 200, headers: HTTPHeaders()) } catch { errors.value.append("second-head") }
            do { try await sink.write(Data("abc".utf8)) } catch { errors.value.append("overlong") }
            try? await sink.end()
        }
        let (server, _) = try startServer(handler)
        _ = try? await session.data(from: try url(server, "/x"))
        XCTAssertEqual(errors.value, ["write-before-head", "bad-status", "second-head", "overlong"])
    }

    // MARK: Cancellation and limits

    func testClientDisconnectCancelsTheHandlerTask() throws {
        let cancelled = expectation(description: "handler cancelled")
        let handler = RecordingHandler { _, sink in
            try? await sink.head(status: 200, headers: HTTPHeaders())
            try? await sink.write(Data("started".utf8))
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            if Task.isCancelled { cancelled.fulfill() }
        }
        let (server, port) = try startServer(handler)
        let p = try prefix(server, pane: UUID())
        let client = try RawClient(port: port)
        client.send("POST \(p)/v1/messages HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: 2\r\n\r\n{}")
        _ = client.read(until: { String(decoding: $0, as: UTF8.self).contains("started") })
        client.close()
        wait(for: [cancelled], timeout: 5)
        XCTAssertTrue(waitUntil { server.openConnectionCount == 0 })
    }

    func testStopCancelsHandlersAndRefusesNewConnections() throws {
        let cancelled = expectation(description: "handler cancelled")
        let started = expectation(description: "handler started")
        let handler = RecordingHandler { _, _ in
            started.fulfill()
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            if Task.isCancelled { cancelled.fulfill() }
        }
        let (server, port) = try startServer(handler)
        let p = try prefix(server, pane: UUID())
        let client = try RawClient(port: port)
        client.send("GET \(p)/a HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
        wait(for: [started], timeout: 5)
        server.stop()
        wait(for: [cancelled], timeout: 5)
        XCTAssertTrue(client.readToEnd().closed)
        XCTAssertNil(server.port)
        XCTAssertNil(server.baseURL(for: UUID()))
        XCTAssertThrowsError(try RawClient(port: port))
        XCTAssertThrowsError(try server.start()) { XCTAssertEqual($0 as? GatewayServerError, .stopped) }
    }

    func testConnectionsBeyondTheLimitAreRefused() throws {
        var limits = GatewayServer.Limits()
        limits.maxConnections = 2
        let handler = RecordingHandler()
        let (server, port) = try startServer(handler, limits: limits)
        let a = try RawClient(port: port)
        let b = try RawClient(port: port)
        XCTAssertTrue(waitUntil { server.openConnectionCount == 2 })
        let c = try RawClient(port: port)
        let refused = c.readToEnd(timeout: 3)
        XCTAssertTrue(refused.closed)
        XCTAssertTrue(refused.data.isEmpty)
        XCTAssertEqual(server.openConnectionCount, 2)
        let p = try prefix(server, pane: UUID())
        a.send("GET \(p)/still-served HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
        XCTAssertTrue(String(decoding: a.read(until: { String(decoding: $0, as: UTF8.self).hasSuffix("0\r\n\r\n") }),
                             as: UTF8.self).contains("ok /still-served"))
        b.close()
        XCTAssertTrue(waitUntil { server.openConnectionCount == 1 })
    }

    func testIncompleteHeadAndIdleConnectionsTimeOut() throws {
        var limits = GatewayServer.Limits()
        limits.headTimeout = 0.3
        limits.idleTimeout = 0.5
        let handler = RecordingHandler()
        let (server, port) = try startServer(handler, limits: limits)

        let slow = try RawClient(port: port)
        let begun = Date()
        for byte in "GET /p/".utf8 {
            slow.send(String(UnicodeScalar(byte)))
            usleep(50_000)
        }
        let r1 = slow.readToEnd(timeout: 3)
        XCTAssertTrue(r1.closed)
        XCTAssertLessThan(Date().timeIntervalSince(begun), 2)

        let idle = try RawClient(port: port)
        let p = try prefix(server, pane: UUID())
        idle.send("GET \(p)/a HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
        let r2 = idle.readToEnd(timeout: 3)
        XCTAssertTrue(r2.closed, "kept-alive connection closed once idle")
        XCTAssertTrue(String(decoding: r2.data, as: UTF8.self).contains("ok /a"))
        XCTAssertTrue(waitUntil { server.openConnectionCount == 0 })
    }

    // MARK: Binding and identity

    func testListensOnIPv4LoopbackOnly() throws {
        let (_, port) = try startServer(RecordingHandler())
        XCTAssertNoThrow(try RawClient(port: port))
        XCTAssertFalse(RawClient.canConnectIPv6Loopback(port: port))
        let others = RawClient.nonLoopbackIPv4Addresses()
        for address in others {
            XCTAssertThrowsError(try RawClient(port: port, host: address), "reachable on \(address)")
        }
        if others.isEmpty { throw XCTSkip("no non-loopback IPv4 interface to probe") }
    }

    func testTwoServersGetDifferentPortsAndSecrets() throws {
        let one = GatewayServer(handler: RecordingHandler())
        let two = GatewayServer(handler: RecordingHandler())
        servers += [one, two]
        XCTAssertNil(one.baseURL(for: UUID()))
        let p1 = try one.start()
        let p2 = try two.start()
        XCTAssertEqual(try one.start(), p1)
        XCTAssertNotEqual(p1, p2)
        let pane = UUID()
        let u1 = try XCTUnwrap(one.baseURL(for: pane))
        let u2 = try XCTUnwrap(two.baseURL(for: pane))
        XCTAssertTrue(u1.hasPrefix("http://127.0.0.1:\(p1)/p/\(pane.uuidString)/"))
        XCTAssertNotEqual(u1.split(separator: "/").last, u2.split(separator: "/").last)
        XCTAssertTrue(GatewayServer.isValidBaseURL(u1))
        XCTAssertTrue(GatewayServer.isValidBaseURL(u2))
    }

    func testMakeSecretIsUnpaddedBase64URLOf32RandomBytes() {
        var seen = Set<String>()
        for _ in 0..<50 {
            let s = GatewayServer.makeSecret()
            XCTAssertEqual(s.count, 43)
            XCTAssertTrue(s.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" || $0 == "_"
            })
            seen.insert(s)
        }
        XCTAssertEqual(seen.count, 50)
    }

    func testBaseURLValidationIsExact() {
        let pane = "0A1B2C3D-4E5F-6071-8293-A4B5C6D7E8F9"
        let secret = String(repeating: "aZ0_-", count: 5)
        XCTAssertTrue(GatewayServer.isValidBaseURL("http://127.0.0.1:8080/p/\(pane)/\(secret)"))
        let bad = [
            "http://127.0.0.1:8080/p/\(pane)/\(secret)\n",
            "http://127.0.0.1:8080/p/\(pane)/\(secret)/",
            "http://127.0.0.1:8080/p/\(pane.lowercased())/\(secret)",
            "http://localhost:8080/p/\(pane)/\(secret)",
            "https://127.0.0.1:8080/p/\(pane)/\(secret)",
            "http://127.0.0.1:123456/p/\(pane)/\(secret)",
            "http://127.0.0.1:8080/p/\(pane)/short",
            "http://127.0.0.1:8080/p/\(pane)/\(String(repeating: "a", count: 65))",
            "http://127.0.0.1:8080/p/\(pane)/\(secret)$(id)",
            " http://127.0.0.1:8080/p/\(pane)/\(secret)",
            "http://127.0.0.1:8080/p/\(pane)/\(secret.dropLast())=",
        ]
        for s in bad { XCTAssertFalse(GatewayServer.isValidBaseURL(s), s) }
    }

    func testInvalidCustomSecretYieldsNoBaseURL() throws {
        let server = GatewayServer(handler: RecordingHandler(), secret: "has space and;semicolon")
        servers.append(server)
        _ = try server.start()
        XCTAssertNil(server.baseURL(for: UUID()))
    }
}

// MARK: Test doubles

private final class Flag<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class RecordingHandler: GatewayHandling, @unchecked Sendable {
    typealias Behavior = @Sendable (GatewayRequest, ResponseSink) async -> Void

    static let echo: Behavior = { request, sink in
        try? await sink.send(GatewayReply(status: 200, body: Data("ok \(request.path)".utf8)))
    }

    private let lock = NSLock()
    private var recorded: [GatewayRequest] = []
    private let behavior: Behavior

    init(_ behavior: @escaping Behavior = RecordingHandler.echo) { self.behavior = behavior }

    var requests: [GatewayRequest] { lock.withLock { recorded } }

    func handle(_ request: GatewayRequest, sink: ResponseSink) async {
        lock.withLock { recorded.append(request) }
        await behavior(request, sink)
    }
}

/// A blocking BSD-socket client, for bytes no well-behaved HTTP client would send.
private final class RawClient {
    private var fd: Int32

    init(port: UInt16, host: String = "127.0.0.1") throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EBADF) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)
        var timeout = timeval(tv_sec: 0, tv_usec: 100_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ECONNREFUSED)
        }
    }

    deinit { close() }

    func send(_ s: String) {
        let bytes = Array(s.utf8)
        _ = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
    }

    func close() {
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
    }

    /// Reads until `done` holds for everything read so far, the peer closes, or the time runs out.
    func read(until done: (Data) -> Bool, timeout: TimeInterval = 5) -> Data {
        var data = Data()
        let deadline = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 65536)
        while Date() < deadline && !done(data) {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n > 0 {
                data.append(contentsOf: buf[0..<n])
            } else if n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK) {
                break
            }
        }
        return data
    }

    /// Everything until the peer closes; `closed` is false if it was still open at the deadline.
    func readToEnd(timeout: TimeInterval = 5) -> (data: Data, closed: Bool) {
        var data = Data()
        let deadline = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 65536)
        while Date() < deadline {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n > 0 {
                data.append(contentsOf: buf[0..<n])
            } else if n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK) {
                return (data, true)
            }
        }
        return (data, false)
    }

    static func canConnectIPv6Loopback(port: UInt16) -> Bool {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in6()
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = port.bigEndian
        addr.sin6_addr = in6addr_loopback
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        return rc == 0
    }

    static func nonLoopbackIPv4Addresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var out: [String] = []
        var cursor = head
        while let ifa = cursor {
            defer { cursor = ifa.pointee.ifa_next }
            let flags = Int32(ifa.pointee.ifa_flags)
            guard let sa = ifa.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                out.append(String(cString: host))
            }
        }
        return out
    }
}

import XCTest
@testable import ManagerKit

final class HTTPWireTests: XCTestCase {
    // MARK: Helpers

    /// Feeds `wire` in pieces of `size` bytes, collecting every request the parser completes.
    private func parse(_ wire: Data, chunkSize size: Int) throws -> (requests: [HTTPRequest], parser: HTTPRequestParser) {
        var parser = HTTPRequestParser()
        var out: [HTTPRequest] = []
        var i = 0
        while i < wire.count {
            parser.feed(wire.subdata(in: i..<min(i + size, wire.count)))
            while let r = try parser.next() { out.append(r) }
            i += size
        }
        return (out, parser)
    }

    private func parseAll(_ wire: String) throws -> [HTTPRequest] {
        try parse(Data(wire.utf8), chunkSize: wire.utf8.count).requests
    }

    private func assertRejects(_ wire: String, _ expected: HTTPWireError, file: StaticString = #filePath,
                               line: UInt = #line) {
        assertRejects(Data(wire.utf8), expected, file: file, line: line)
    }

    private func assertRejects(_ wire: Data, _ expected: HTTPWireError, file: StaticString = #filePath,
                               line: UInt = #line) {
        var parser = HTTPRequestParser()
        parser.feed(wire)
        XCTAssertThrowsError(try { while try parser.next() != nil {} }(), file: file, line: line) { error in
            XCTAssertEqual(error as? HTTPWireError, expected, file: file, line: line)
        }
        // A failed parser stays failed: the connection's framing can no longer be trusted.
        parser.feed(Data("GET / HTTP/1.1\r\nHost: a\r\n\r\n".utf8))
        XCTAssertThrowsError(try parser.next(), file: file, line: line)
    }

    private let pipelined = "POST /p/x/v1/messages?beta=true HTTP/1.1\r\nHost: 127.0.0.1:9\r\n"
        + "Content-Type: application/json\r\nContent-Length: 11\r\n\r\n{\"a\":\"bé\"}"
        + "POST /up HTTP/1.1\r\nHost: localhost:9\r\nTransfer-Encoding: chunked\r\n\r\n"
        + "4;name=value\r\nWiki\r\n5\r\npedia\r\nE\r\n in\r\n\r\nchunks.\r\n0\r\nX-Trailer: ignored\r\n\r\n"
        + "\r\nGET /last HTTP/1.0\r\n\r\n"

    private func checkPipelined(_ got: [HTTPRequest], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(got.count, 3, file: file, line: line)
        guard got.count == 3 else { return }
        XCTAssertEqual(got[0].method, "POST", file: file, line: line)
        XCTAssertEqual(got[0].target, "/p/x/v1/messages?beta=true", file: file, line: line)
        XCTAssertEqual(got[0].headers["content-type"], "application/json", file: file, line: line)
        XCTAssertEqual(got[0].body, Data("{\"a\":\"bé\"}".utf8), file: file, line: line)
        XCTAssertEqual(got[1].target, "/up", file: file, line: line)
        XCTAssertEqual(String(decoding: got[1].body, as: UTF8.self), "Wikipedia in\r\n\r\nchunks.", file: file, line: line)
        XCTAssertNil(got[1].headers["x-trailer"], file: file, line: line)
        XCTAssertEqual(got[2].method, "GET", file: file, line: line)
        XCTAssertEqual(got[2].version, .http10, file: file, line: line)
        XCTAssertTrue(got[2].body.isEmpty, file: file, line: line)
    }

    // MARK: Parsing

    func testParsesPipelinedRequestsFedOneByteAtATime() throws {
        let (got, parser) = try parse(Data(pipelined.utf8), chunkSize: 1)
        checkPipelined(got)
        XCTAssertEqual(parser.bufferedByteCount, 0)
        XCTAssertFalse(parser.hasPartialRequest)
    }

    func testParsesPipelinedRequestsInEveryFixedChunking() throws {
        let wire = Data(pipelined.utf8)
        for size in 2...wire.count {
            checkPipelined(try parse(wire, chunkSize: size).requests)
        }
    }

    func testParsesPipelinedRequestsInRandomChunkings() throws {
        let wire = Data(pipelined.utf8)
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            var parser = HTTPRequestParser()
            var got: [HTTPRequest] = []
            var i = 0
            while i < wire.count {
                let n = Int.random(in: 1...40, using: &rng)
                parser.feed(wire.subdata(in: i..<min(i + n, wire.count)))
                while let r = try parser.next() { got.append(r) }
                i += n
            }
            checkPipelined(got)
        }
    }

    func testKeepsLeftoverBytesForTheNextRequest() throws {
        var parser = HTTPRequestParser()
        parser.feed(Data("GET /a HTTP/1.1\r\nHost: h\r\n\r\nGET /b HT".utf8))
        XCTAssertEqual(try parser.next()?.target, "/a")
        XCTAssertNil(try parser.next())
        XCTAssertTrue(parser.hasPartialRequest)
        XCTAssertEqual(parser.bufferedByteCount, 9)
        parser.feed(Data("TP/1.1\r\nHost: h\r\n\r\n".utf8))
        XCTAssertEqual(try parser.next()?.target, "/b")
    }

    func testExposesTheHeadBeforeTheBodyArrives() throws {
        var parser = HTTPRequestParser()
        parser.feed(Data("PUT /x HTTP/1.1\r\nHost: h\r\nExpect: 100-continue\r\nContent-Length: 4\r\n\r\nab".utf8))
        XCTAssertNil(try parser.next())
        XCTAssertEqual(parser.head?.method, "PUT")
        XCTAssertEqual(parser.head?.expectsContinue, true)
        parser.feed(Data("cd".utf8))
        let r = try parser.next()
        XCTAssertEqual(r?.body, Data("abcd".utf8))
        XCTAssertNil(parser.head)
    }

    func testHeadersKeepOrderAndDuplicatesAndTrimWhitespace() throws {
        let r = try parseAll("GET / HTTP/1.1\r\nHost: h\r\nX-A:  one \t\r\nx-a: two\r\nEmpty:\r\n\r\n")[0]
        XCTAssertEqual(r.headers.values("x-a"), ["one", "two"])
        XCTAssertEqual(r.headers["empty"], "")
        XCTAssertEqual(r.headers.fields.map(\.name), ["Host", "X-A", "x-a", "Empty"])
    }

    func testConnectionCloseAndHTTP10WantClose() throws {
        XCTAssertFalse(try parseAll("GET / HTTP/1.1\r\nHost: h\r\n\r\n")[0].head.wantsClose)
        XCTAssertTrue(try parseAll("GET / HTTP/1.1\r\nHost: h\r\nConnection: keep-alive, Close\r\n\r\n")[0].head.wantsClose)
        XCTAssertTrue(try parseAll("GET / HTTP/1.0\r\n\r\n")[0].head.wantsClose)
    }

    func testAcceptsRepeatedEqualContentLengthsAndLeadingZeroChunkSizes() throws {
        let r = try parseAll("POST / HTTP/1.1\r\nHost: h\r\nContent-Length: 3, 3\r\nContent-Length: 3\r\n\r\nabc")
        XCTAssertEqual(r[0].body, Data("abc".utf8))
        let c = try parseAll("POST / HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: Chunked\r\n\r\n"
            + "00000000000000000003 \t;ext\r\nabc\r\n0\r\n\r\n")
        XCTAssertEqual(c[0].body, Data("abc".utf8))
    }

    // MARK: Rejections

    func testRejectsMalformedRequestLines() {
        assertRejects("GET  / HTTP/1.1\r\nHost: h\r\n\r\n", .malformed("malformed request line"))
        assertRejects("GET /\r\nHost: h\r\n\r\n", .malformed("malformed request line"))
        assertRejects("GET http://evil/ HTTP/1.1\r\nHost: h\r\n\r\n",
                      .malformed("request target must be an origin-form path"))
        assertRejects("GET * HTTP/1.1\r\nHost: h\r\n\r\n", .malformed("request target must be an origin-form path"))
        assertRejects("GET /a\u{7F}b HTTP/1.1\r\nHost: h\r\n\r\n", .malformed("request target must be an origin-form path"))
        assertRejects("GET /é HTTP/1.1\r\nHost: h\r\n\r\n", .malformed("request target must be an origin-form path"))
        assertRejects("GET / HTTP/1.1\nHost: h\r\n\r\n", .malformed("bare CR or LF in request head"))
        assertRejects("G(T / HTTP/1.1\r\nHost: h\r\n\r\n", .malformed("malformed method"))
    }

    func testRejectsUnknownMethodsAndVersions() {
        assertRejects("TRACE / HTTP/1.1\r\nHost: h\r\n\r\n", .notImplemented("method not supported"))
        assertRejects("CONNECT / HTTP/1.1\r\nHost: h\r\n\r\n", .notImplemented("method not supported"))
        assertRejects("get / HTTP/1.1\r\nHost: h\r\n\r\n", .notImplemented("method not supported"))
        assertRejects("GET / HTTP/2.0\r\nHost: h\r\n\r\n", .versionNotSupported)
        assertRejects("GET / HTTP/1.2\r\nHost: h\r\n\r\n", .versionNotSupported)
        assertRejects("GET / http/1.1\r\nHost: h\r\n\r\n", .malformed("malformed HTTP version"))
        XCTAssertEqual(HTTPWireError.versionNotSupported.status, 505)
        XCTAssertEqual(HTTPWireError.notImplemented("x").status, 501)
    }

    func testRejectsOverlongTargetsAndHeads() {
        let long = "/" + String(repeating: "a", count: HTTPRequestParser.maxTargetBytes)
        assertRejects("GET \(long) HTTP/1.1\r\nHost: h\r\n\r\n", .targetTooLong)
        let filler = String(repeating: "x", count: 1000)
        var head = "GET / HTTP/1.1\r\nHost: h\r\n"
        for i in 0..<70 { head += "X-\(i): \(filler)\r\n" }
        assertRejects(head + "\r\n", .headTooLarge)
        // Without a terminating blank line the limit still applies, so memory stays bounded.
        assertRejects(head, .headTooLarge)
        XCTAssertEqual(HTTPWireError.headTooLarge.status, 431)
    }

    func testRejectsTooManyHeaderFields() {
        var head = "GET / HTTP/1.1\r\nHost: h\r\n"
        for i in 0..<HTTPRequestParser.maxHeaderFields { head += "X-\(i): v\r\n" }
        assertRejects(head + "\r\n", .headTooLarge)
    }

    func testRejectsInvalidHeaderLines() {
        assertRejects("GET / HTTP/1.1\r\nHost: h\r\nX-A: a\r\n folded\r\n\r\n", .malformed("obsolete header line folding"))
        assertRejects("GET / HTTP/1.1\r\nHost: h\r\nX-A : a\r\n\r\n", .malformed("invalid header name"))
        assertRejects("GET / HTTP/1.1\r\nHost: h\r\nX(A): a\r\n\r\n", .malformed("invalid header name"))
        assertRejects("GET / HTTP/1.1\r\nHost: h\r\n: a\r\n\r\n", .malformed("invalid header name"))
        assertRejects("GET / HTTP/1.1\r\nHost: h\r\nNoColon\r\n\r\n", .malformed("header without colon"))
        assertRejects("GET / HTTP/1.1\r\nHost: h\r\nX-A: a\u{0}b\r\n\r\n", .malformed("invalid header value"))
        assertRejects("GET / HTTP/1.1\r\nHost: h\r\nX-A: a\u{1B}b\r\n\r\n", .malformed("invalid header value"))
        assertRejects("GET / HTTP/1.1\r\nHost: h\r\nX-A: a\rb\r\n\r\n", .malformed("bare CR or LF in request head"))
        var invalidUTF8 = Data("GET / HTTP/1.1\r\nHost: h\r\nX-A: ".utf8)
        invalidUTF8.append(contentsOf: [0xFF, 0xFE])
        invalidUTF8.append(Data("\r\n\r\n".utf8))
        assertRejects(invalidUTF8, .malformed("invalid header value"))
    }

    func testRequiresExactlyOneHostOnHTTP11() {
        assertRejects("GET / HTTP/1.1\r\n\r\n", .malformed("exactly one Host header is required"))
        assertRejects("GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n", .malformed("exactly one Host header is required"))
    }

    func testRejectsBadContentLengths() {
        let base = "POST / HTTP/1.1\r\nHost: h\r\n"
        assertRejects(base + "Content-Length: abc\r\n\r\n", .malformed("invalid Content-Length"))
        assertRejects(base + "Content-Length: -1\r\n\r\n", .malformed("invalid Content-Length"))
        assertRejects(base + "Content-Length: +1\r\n\r\n", .malformed("invalid Content-Length"))
        assertRejects(base + "Content-Length: 0x10\r\n\r\n", .malformed("invalid Content-Length"))
        assertRejects(base + "Content-Length:\r\n\r\n", .malformed("invalid Content-Length"))
        assertRejects(base + "Content-Length: 1,\r\n\r\n", .malformed("invalid Content-Length"))
        assertRejects(base + "Content-Length: 1\r\nContent-Length: 2\r\n\r\n",
                      .malformed("conflicting Content-Length values"))
        assertRejects(base + "Content-Length: 67108865\r\n\r\n", .bodyTooLarge)
        assertRejects(base + "Content-Length: 99999999999999999999999999\r\n\r\n", .bodyTooLarge)
        XCTAssertEqual(HTTPWireError.bodyTooLarge.status, 413)
    }

    func testRejectsSmugglingShapedTransferEncodings() {
        let base = "POST / HTTP/1.1\r\nHost: h\r\n"
        assertRejects(base + "Content-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n",
                      .malformed("both Content-Length and Transfer-Encoding"))
        assertRejects(base + "Transfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n",
                      .malformed("both Content-Length and Transfer-Encoding"))
        assertRejects(base + "Transfer-Encoding: gzip, chunked\r\n\r\n", .notImplemented("transfer coding not supported"))
        assertRejects(base + "Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n",
                      .notImplemented("transfer coding not supported"))
        assertRejects(base + "Transfer-Encoding: identity\r\n\r\n", .notImplemented("transfer coding not supported"))
        assertRejects("POST / HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n",
                      .malformed("Transfer-Encoding on HTTP/1.0"))
    }

    func testRejectsMalformedChunks() {
        let base = "POST / HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n"
        assertRejects(base + "zz\r\n", .malformed("invalid chunk size"))
        assertRejects(base + "-1\r\n", .malformed("invalid chunk size"))
        assertRejects(base + "3 x\r\n", .malformed("invalid chunk extension"))
        assertRejects(base + "3;a\u{1}\r\n", .malformed("invalid chunk extension"))
        assertRejects(base + "3\r\nabcX\r\n", .malformed("chunk data not followed by CRLF"))
        assertRejects(base + String(repeating: "0", count: 5000), .malformed("chunk size line too long"))
        assertRejects(base + "ffffffffffffffff\r\n", .bodyTooLarge)
        assertRejects(base + "4000001\r\n", .bodyTooLarge)
    }

    func testChunkedBodiesShareTheTotalLimit() {
        var parser = HTTPRequestParser()
        parser.feed(Data("POST / HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
        let chunk = Data(repeating: 0x61, count: 1 << 20)
        var framed = Data("100000\r\n".utf8)
        framed.append(chunk)
        framed.append(Data("\r\n".utf8))
        var thrown: HTTPWireError?
        for _ in 0..<65 {
            parser.feed(framed)
            do { _ = try parser.next() } catch { thrown = error as? HTTPWireError; break }
        }
        parser.feed(Data("1\r\n".utf8))
        if thrown == nil { XCTAssertThrowsError(try parser.next()) { thrown = $0 as? HTTPWireError } }
        XCTAssertEqual(thrown, .bodyTooLarge)
    }

    func testRejectsOversizedTrailers() {
        let trailer = "X-T: " + String(repeating: "t", count: 1000) + "\r\n"
        let wire = "POST / HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n"
            + String(repeating: trailer, count: 70) + "\r\n"
        assertRejects(wire, .headTooLarge)
    }

    func testErrorMessagesNeverEchoClientBytes() {
        let secretish = "sk-ant-SECRET"
        var parser = HTTPRequestParser()
        parser.feed(Data("POST / HTTP/1.1\r\nHost: h\r\nX-Api-Key: \(secretish)\u{1}\r\n\r\n".utf8))
        XCTAssertThrowsError(try parser.next()) { error in
            let e = error as? HTTPWireError
            XCTAssertFalse(e?.message.contains(secretish) ?? true)
            XCTAssertFalse(String(describing: error).contains(secretish))
        }
    }

    // MARK: Serializing

    func testSerializesHeadAndDropsInvalidHeaders() {
        var h = HTTPHeaders()
        h.add("content-type", "text/event-stream")
        h.add("x-evil", "a\r\nSet-Cookie: b")
        h.add("bad name", "v")
        h.add("x-ok", "1")
        let wire = String(decoding: HTTPWire.head(status: 200, headers: h), as: UTF8.self)
        XCTAssertEqual(wire, "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nx-ok: 1\r\n\r\n")
        XCTAssertTrue(String(decoding: HTTPWire.head(status: 42, headers: HTTPHeaders()), as: UTF8.self)
            .hasPrefix("HTTP/1.1 500 Internal Server Error\r\n"))
        XCTAssertEqual(HTTPWire.reasonPhrase(431), "Request Header Fields Too Large")
        XCTAssertEqual(HTTPWire.reasonPhrase(299), "Status")
    }

    func testChunkEncodingFramesDataAndNeverEmitsAnEarlyTerminator() {
        XCTAssertEqual(HTTPWire.chunk(Data("hello world, chunked".utf8)), Data("14\r\nhello world, chunked\r\n".utf8))
        XCTAssertEqual(HTTPWire.chunk(Data()), Data())
        XCTAssertEqual(HTTPWire.lastChunk, Data("0\r\n\r\n".utf8))
        // What the serializer writes, the parser reads back.
        var wire = Data("POST / HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        let payload = Data((0..<3000).map { UInt8($0 % 251) })
        wire.append(HTTPWire.chunk(payload.prefix(1000)))
        wire.append(HTTPWire.chunk(Data()))
        wire.append(HTTPWire.chunk(payload.suffix(2000)))
        wire.append(HTTPWire.lastChunk)
        var parser = HTTPRequestParser()
        parser.feed(wire)
        XCTAssertEqual(try parser.next()?.body, payload)
    }

    func testPrepareResponseChoosesFramingAndOwnsConnectionHeaders() {
        let get = HTTPRequestHead(method: "GET", target: "/", headers: HTTPHeaders([("Host", "h")]))
        var h = HTTPHeaders([("content-type", "application/json"), ("Connection", "upgrade"),
                             ("Transfer-Encoding", "gzip"), ("keep-alive", "x")])
        var p = HTTPWire.prepareResponse(status: 200, headers: h, request: get)
        XCTAssertEqual(p.framing, .chunked)
        XCTAssertFalse(p.close)
        XCTAssertEqual(p.headers.fields.map(\.name), ["content-type", "transfer-encoding"])

        h.add("Content-Length", "12")
        p = HTTPWire.prepareResponse(status: 200, headers: h, request: get)
        XCTAssertEqual(p.framing, .contentLength(12))
        XCTAssertNil(p.headers["transfer-encoding"])
        XCTAssertEqual(p.headers["content-length"], "12")

        p = HTTPWire.prepareResponse(status: 200, headers: HTTPHeaders([("Content-Length", "nope")]), request: get)
        XCTAssertEqual(p.framing, .chunked)
        XCTAssertNil(p.headers["content-length"])

        p = HTTPWire.prepareResponse(status: 204, headers: HTTPHeaders([("Content-Length", "3")]), request: get)
        XCTAssertEqual(p.framing, .none)
        XCTAssertTrue(p.headers.fields.isEmpty)

        p = HTTPWire.prepareResponse(status: 304, headers: HTTPHeaders(), request: get)
        XCTAssertEqual(p.framing, .none)
        XCTAssertNil(p.headers["transfer-encoding"])

        let head = HTTPRequestHead(method: "HEAD", target: "/", headers: HTTPHeaders([("Host", "h")]))
        p = HTTPWire.prepareResponse(status: 200, headers: HTTPHeaders([("Content-Length", "99")]), request: head)
        XCTAssertEqual(p.framing, .none)
        XCTAssertEqual(p.headers["content-length"], "99")

        let closing = HTTPRequestHead(method: "GET", target: "/",
                                      headers: HTTPHeaders([("Host", "h"), ("Connection", "close")]))
        p = HTTPWire.prepareResponse(status: 200, headers: HTTPHeaders(), request: closing)
        XCTAssertTrue(p.close)
        XCTAssertEqual(p.headers["connection"], "close")

        let old = HTTPRequestHead(method: "GET", target: "/", version: .http10)
        p = HTTPWire.prepareResponse(status: 200, headers: HTTPHeaders(), request: old)
        XCTAssertEqual(p.framing, .untilClose)
        XCTAssertTrue(p.close)
        XCTAssertNil(p.headers["transfer-encoding"])
    }

    func testPlainReplyIsSelfContainedAndCloses() {
        let wire = String(decoding: HTTPWire.plainReply(status: 404, message: "not found"), as: UTF8.self)
        XCTAssertEqual(wire, "HTTP/1.1 404 Not Found\r\ncontent-type: text/plain; charset=utf-8\r\n"
            + "content-length: 10\r\nconnection: close\r\n\r\nnot found\n")
        let headOnly = String(decoding: HTTPWire.plainReply(status: 404, message: "not found", headOnly: true),
                              as: UTF8.self)
        XCTAssertTrue(headOnly.hasSuffix("connection: close\r\n\r\n"))
    }
}

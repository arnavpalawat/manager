import XCTest
@testable import ManagerKit

final class SSETests: XCTestCase {
    func testParsesEventsAcrossArbitraryChunkBoundaries() {
        let wire = "event: a\ndata: {\"x\":1}\n\n: comment\ndata: one\ndata: two\r\n\r\nevent: b\rdata: é\r\r"
        let expected = [
            SSEEvent(event: "a", data: "{\"x\":1}"),
            SSEEvent(event: nil, data: "one\ntwo"),
            SSEEvent(event: "b", data: "é"),
        ]
        let bytes = Data(wire.utf8)
        for size in 1...bytes.count {
            var parser = SSEParser()
            var got: [SSEEvent] = []
            var i = 0
            while i < bytes.count {
                got += parser.feed(bytes.subdata(in: i..<min(i + size, bytes.count)))
                i += size
            }
            // A lone trailing CR is held back in case LF follows; one more byte releases it.
            got += parser.feed(Data("\n".utf8))
            XCTAssertEqual(got, expected, "chunk size \(size)")
        }
    }

    func testIgnoresEventsWithoutDataAndUnknownFields() {
        var parser = SSEParser()
        XCTAssertEqual(parser.feed(Data("event: ping\n\nid: 7\nretry: 5\ndata:x\n\n".utf8)),
                       [SSEEvent(event: nil, data: "x")])
    }

    func testUnterminatedEventIsDiscardedOnReset() {
        var parser = SSEParser()
        XCTAssertEqual(parser.feed(Data("data: partial\n".utf8)), [])
        parser.reset()
        XCTAssertEqual(parser.feed(Data("\ndata: next\n\n".utf8)), [SSEEvent(event: nil, data: "next")])
    }

    func testEncodeRoundTripsAndNeverEmitsBareNewlinesInFields() {
        let events = [
            SSEEvent(event: "message_start", data: "{\"a\":\"b\"}"),
            SSEEvent(event: nil, data: "line one\nline two"),
            SSEEvent(event: "bad\nname", data: "x\r\ny"),
        ]
        var parser = SSEParser()
        let got = events.flatMap { parser.feed($0.encoded) }
        XCTAssertEqual(got, [
            events[0],
            events[1],
            SSEEvent(event: "bad name", data: "x\ny"),
        ])
    }
}

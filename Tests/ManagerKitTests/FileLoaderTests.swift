import XCTest
@testable import ManagerKit

final class FileLoaderTests: XCTestCase {
    func tmp(_ data: Data) -> String {
        let p = (NSTemporaryDirectory() as NSString).appendingPathComponent("fl-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: p, contents: data)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: p) }
        return p
    }

    func testUTF8Text() {
        XCTAssertEqual(FileLoader.load(tmp(Data("héllo\n".utf8))), .text("héllo\n"))
    }

    func testBinaryDetected() {
        XCTAssertEqual(FileLoader.load(tmp(Data([0x89, 0x50, 0x00, 0x47]))), .binary)
    }

    func testTooLarge() {
        XCTAssertEqual(FileLoader.load(tmp(Data(repeating: 0x41, count: 11)), maxBytes: 10), .tooLarge(bytes: 11))
    }

    func testLatin1Fallback() {
        // 0xE9 alone is invalid UTF-8 but valid Latin-1 'é'.
        XCTAssertEqual(FileLoader.load(tmp(Data([0x63, 0x61, 0x66, 0xE9]))), .text("café", encoding: .isoLatin1))
    }

    func testMissingFile() {
        XCTAssertEqual(FileLoader.load("/nonexistent/\(UUID())"), .unreadable)
    }

    func testFIFOIsRefusedWithoutBlocking() {
        let p = (NSTemporaryDirectory() as NSString).appendingPathComponent("fl-fifo-\(UUID().uuidString)")
        XCTAssertEqual(mkfifo(p, 0o600), 0)
        defer { unlink(p) }
        XCTAssertEqual(FileLoader.load(p), .unreadable)
    }

    func testDirectoryIsUnreadable() {
        XCTAssertEqual(FileLoader.load(NSTemporaryDirectory()), .unreadable)
    }

    func testExactlyAtLimitLoads() {
        XCTAssertEqual(FileLoader.load(tmp(Data(repeating: 0x41, count: 10)), maxBytes: 10), .text("AAAAAAAAAA"))
    }

    func testEmptyFile() {
        XCTAssertEqual(FileLoader.load(tmp(Data())), .text(""))
    }
}

import XCTest
@testable import ManagerKit

final class FileSaverTests: XCTestCase {
    func tmp(_ contents: String = "A=1\n", mode: Int? = nil) -> String {
        let p = (NSTemporaryDirectory() as NSString).appendingPathComponent("fs-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: p, contents: Data(contents.utf8),
                                       attributes: mode.map { [.posixPermissions: $0] })
        addTeardownBlock { try? FileManager.default.removeItem(atPath: p) }
        return p
    }

    func mode(_ p: String) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: p))?[.posixPermissions] as? Int
    }

    func testRoundTrip() throws {
        let p = tmp()
        try FileSaver.save("A=2\nB=\"x y\"\n", encoding: .utf8, to: p, ifUnmodifiedSince: FileSaver.modificationDate(p))
        XCTAssertEqual(FileLoader.load(p), .text("A=2\nB=\"x y\"\n"))
    }

    func testShorterTextTruncates() throws {
        let p = tmp("LONG_VALUE=0123456789\n")
        try FileSaver.save("A=1\n", encoding: .utf8, to: p, ifUnmodifiedSince: nil)
        XCTAssertEqual(FileLoader.load(p), .text("A=1\n"))
    }

    func testKeepsRestrictivePermissions() throws {
        let p = tmp(mode: 0o600)
        try FileSaver.save("SECRET=1\n", encoding: .utf8, to: p, ifUnmodifiedSince: nil)
        XCTAssertEqual(mode(p), 0o600)
    }

    func testWritesThroughSymlink() throws {
        let target = tmp()
        let link = target + "-link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: link) }
        try FileSaver.save("B=2\n", encoding: .utf8, to: link, ifUnmodifiedSince: nil)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), target, "link must survive")
        XCTAssertEqual(FileLoader.load(target), .text("B=2\n"))
    }

    func testRefusesWhenChangedOnDisk() throws {
        let p = tmp()
        let stale = FileSaver.modificationDate(p)!.addingTimeInterval(-10)
        XCTAssertThrowsError(try FileSaver.save("X\n", encoding: .utf8, to: p, ifUnmodifiedSince: stale)) {
            XCTAssertEqual($0 as? FileSaver.Failure, .changedOnDisk)
        }
        XCTAssertEqual(FileLoader.load(p), .text("A=1\n"), "refused save must not touch the file")
    }

    func testRefusesWhenDeletedSinceLoad() throws {
        let p = tmp()
        let seen = FileSaver.modificationDate(p)
        try FileManager.default.removeItem(atPath: p)
        XCTAssertThrowsError(try FileSaver.save("X\n", encoding: .utf8, to: p, ifUnmodifiedSince: seen)) {
            XCTAssertEqual($0 as? FileSaver.Failure, .changedOnDisk)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: p))
    }

    func testKeepsLatin1Encoding() throws {
        let p = tmp()
        try FileSaver.save("café", encoding: .isoLatin1, to: p, ifUnmodifiedSince: nil)
        XCTAssertEqual(FileManager.default.contents(atPath: p), Data([0x63, 0x61, 0x66, 0xE9]))
    }

    func testRejectsUnencodableText() throws {
        let p = tmp()
        XCTAssertThrowsError(try FileSaver.save("👋", encoding: .isoLatin1, to: p, ifUnmodifiedSince: nil)) {
            XCTAssertEqual($0 as? FileSaver.Failure, .unencodable)
        }
        XCTAssertEqual(FileLoader.load(p), .text("A=1\n"))
    }
}

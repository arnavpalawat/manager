import XCTest
@testable import ManagerKit

final class AppConfigTests: XCTestCase {
    var store: JSONStore!

    override func setUp() {
        store = JSONStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("cfg-\(UUID().uuidString)"))
    }

    override func tearDown() { try? FileManager.default.removeItem(at: store.directory) }

    func testFirstRunCreatesDefaultFile() {
        let (c, err) = store.loadConfig()
        XCTAssertNil(err)
        XCTAssertEqual(c, AppConfig())
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.url("config.json").path))
    }

    func testPartialFileKeepsDefaults() throws {
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try Data(#"{"env": {"FOO": "bar"}}"#.utf8).write(to: store.url("config.json"))
        let (c, err) = store.loadConfig()
        XCTAssertNil(err)
        XCTAssertEqual(c.env, ["FOO": "bar"])
        XCTAssertEqual(c.scrollbackLines, 5_000)
        XCTAssertFalse(c.haikuSummaries)
    }

    func testInvalidFileIsReportedAndNotOverwritten() throws {
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        let broken = Data(#"{"env": {"FOO": }"#.utf8)
        try broken.write(to: store.url("config.json"))
        let (c, err) = store.loadConfig()
        XCTAssertNotNil(err)
        XCTAssertEqual(c, AppConfig())
        XCTAssertEqual(try Data(contentsOf: store.url("config.json")), broken)
    }

    func testSanitizeClampsAndDropsBadKeys() {
        var c = AppConfig()
        c.scrollbackLines = 10_000_000
        c.env = ["OK": "1", "BAD=KEY": "2", "": "3"]
        XCTAssertEqual(c.sanitized.scrollbackLines, 100_000)
        XCTAssertEqual(c.sanitized.env, ["OK": "1"])
    }

    func testRoundTrip() throws {
        var c = AppConfig()
        c.env = ["A": "1"]
        c.haikuSummaries = true
        try store.save(c, to: "config.json")
        XCTAssertEqual(store.loadConfig().config, c)
    }
}

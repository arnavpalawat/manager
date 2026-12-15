import XCTest
@testable import ManagerKit

final class EnvBuilderTests: XCTestCase {
    func testGlobalOverridesBase() {
        let env = EnvBuilder.build(base: ["A": "1", "B": "2"], global: ["B": "override", "C": "3"])
        XCTAssertTrue(env.contains("A=1"))
        XCTAssertTrue(env.contains("B=override"))
        XCTAssertTrue(env.contains("C=3"))
        XCTAssertFalse(env.contains("B=2"))
    }

    func testInvariantsCannotBeOverridden() {
        let env = EnvBuilder.build(base: ["TERM": "dumb"], global: ["TERM": "vt100"])
        XCTAssertTrue(env.contains("TERM=xterm-256color"))
        XCTAssertEqual(env.filter { $0.hasPrefix("TERM=") }.count, 1)
    }

    func testInvalidKeysAreDropped() {
        let env = EnvBuilder.build(base: [:], global: ["": "x", "BAD=KEY": "y", "OK": "z"])
        XCTAssertTrue(env.contains("OK=z"))
        XCTAssertFalse(env.contains { $0.hasPrefix("=") || $0.hasPrefix("BAD") })
    }

    func testValuesMayContainEquals() {
        let env = EnvBuilder.build(base: [:], global: ["URL": "a=b&c=d"])
        XCTAssertTrue(env.contains("URL=a=b&c=d"))
    }

    func testOutputIsSorted() {
        let env = EnvBuilder.build(base: ["Z": "1", "A": "2"], global: [:])
        XCTAssertEqual(env, env.sorted())
    }
}

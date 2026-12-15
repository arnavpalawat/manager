import XCTest
@testable import ManagerKit

final class ProcArgsTests: XCTestCase {
    func buffer(argc: Int32, exec: String, args: [String], env: [String] = ["PATH=/bin"]) -> Data {
        var d = Data()
        withUnsafeBytes(of: argc) { d.append(contentsOf: $0) }
        d.append(contentsOf: Array(exec.utf8)); d.append(contentsOf: [0, 0, 0, 0]) // padding
        for a in args + env { d.append(contentsOf: Array(a.utf8)); d.append(0) }
        return d
    }

    func testParsesArgvAndStopsBeforeEnv() {
        let d = buffer(argc: 3, exec: "/usr/local/bin/npm", args: ["npm", "run", "dev"])
        XCTAssertEqual(ProcArgs.parse(d), ["npm", "run", "dev"])
    }

    func testEmptyArgument() {
        let d = buffer(argc: 3, exec: "/bin/echo", args: ["echo", "", "x"])
        XCTAssertEqual(ProcArgs.parse(d), ["echo", "", "x"])
    }

    func testGarbageIsSafe() {
        XCTAssertEqual(ProcArgs.parse(Data()), [])
        XCTAssertEqual(ProcArgs.parse(Data([1, 2])), [])
        XCTAssertEqual(ProcArgs.parse(Data([0xff, 0xff, 0xff, 0x7f, 0x41])), [])
    }

    func testDisplayTrimsInterpreterAndPaths() {
        XCTAssertEqual(ProcArgs.display(["/usr/local/bin/node", "/p/node_modules/.bin/vite", "--port", "3000"]),
                       "vite --port 3000")
        XCTAssertEqual(ProcArgs.display(["/usr/bin/python3", "-m", "pytest"]), "python3 -m pytest")
        XCTAssertEqual(ProcArgs.display(["/opt/homebrew/bin/cargo", "test"]), "cargo test")
        XCTAssertEqual(ProcArgs.display(["x", String(repeating: "a", count: 200)], maxLength: 10).count, 10)
    }
}

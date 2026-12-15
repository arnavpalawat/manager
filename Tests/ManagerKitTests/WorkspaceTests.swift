import XCTest
@testable import ManagerKit

final class WorkspaceTests: XCTestCase {
    let a = UUID(), b = UUID()

    var layout: SavedLayout {
        SavedLayout(tree: .split(axis: .horizontal, ratio: 0.6, first: .leaf(a), second: .leaf(b)),
                    panes: [a.uuidString: PaneSpec(kind: .terminal, cwd: "/p"),
                            b.uuidString: PaneSpec(kind: .git)])
    }

    func testTouchOrdersMostRecentFirstAndKeepsLayout() {
        var list = WorkspaceList()
        list.touch("/one", layout: layout, at: Date(timeIntervalSince1970: 1))
        list.touch("/two", layout: nil, at: Date(timeIntervalSince1970: 2))
        list.touch("/one", layout: nil, at: Date(timeIntervalSince1970: 3)) // re-open without new layout
        XCTAssertEqual(list.items.map(\.root), ["/one", "/two"])
        XCTAssertEqual(list.workspace(for: "/one")?.layout, layout)
    }

    func testListIsBounded() {
        var list = WorkspaceList()
        for i in 0..<30 { list.touch("/w\(i)", layout: nil) }
        XCTAssertEqual(list.items.count, WorkspaceList.maxItems)
        XCTAssertEqual(list.items.first?.root, "/w29")
    }

    func testPruneMissing() {
        var list = WorkspaceList()
        list.touch("/gone", layout: nil)
        list.touch("/here", layout: nil)
        list.pruneMissing { $0 == "/here" }
        XCTAssertEqual(list.items.map(\.root), ["/here"])
    }

    func testFreshIDsKeepShapeAndSpecs() {
        let fresh = layout.withFreshIDs()
        XCTAssertTrue(fresh.isValid)
        XCTAssertEqual(Set(fresh.tree.leaves).intersection([a, b]), [])
        XCTAssertEqual(fresh.tree.leaves.compactMap { fresh.spec(for: $0)?.kind }, [.terminal, .git])
        if case .split(_, let r, _, _) = fresh.tree { XCTAssertEqual(r, 0.6) } else { XCTFail() }
    }

    func testValidityDetectsMissingSpec() {
        var l = layout
        l.panes[b.uuidString] = nil
        XCTAssertFalse(l.isValid)
    }

    func testCodableRoundTripAndReadableJSON() throws {
        var list = WorkspaceList()
        list.touch("/p", layout: layout, at: Date(timeIntervalSince1970: 100))
        let data = try JSONEncoder().encode(list)
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceList.self, from: data), list)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(a.uuidString)) // string keys, not [k,v] arrays
    }

    func testCommandImpliesAutostartWhenOmitted() throws {
        let spec = try JSONDecoder().decode(PaneSpec.self, from: Data(#"{"kind":"terminal","command":"npm run dev"}"#.utf8))
        XCTAssertTrue(spec.autostart)
        let plain = try JSONDecoder().decode(PaneSpec.self, from: Data(#"{"kind":"git"}"#.utf8))
        XCTAssertFalse(plain.autostart)
    }
}

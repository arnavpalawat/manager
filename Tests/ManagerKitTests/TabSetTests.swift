import XCTest
@testable import ManagerKit

final class TabSetTests: XCTestCase {
    func testStartsWithOneEmptyActiveTab() {
        let t = TabSet()
        XCTAssertEqual(t.count, 1)
        XCTAssertEqual(t.activeIndex, 0)
        XCTAssertNil(t.active.tree)
    }

    func testAddInsertsAfterActiveAndActivates() {
        var t = TabSet()
        let first = t.active.id
        let b = t.add()
        t.select(0)
        let c = t.add()
        XCTAssertEqual(t.tabs.map(\.id), [first, c, b])
        XCTAssertEqual(t.active.id, c)
    }

    func testRemoveActivatesRightNeighbourThenLeft() {
        var t = TabSet()
        let a = t.active.id, b = t.add(), c = t.add()
        t.select(1) // b
        t.remove(b)
        XCTAssertEqual(t.active.id, c, "right neighbour")
        t.remove(c)
        XCTAssertEqual(t.active.id, a, "falls back left when removing the last")
    }

    func testRemoveInactiveKeepsActiveTab() {
        var t = TabSet()
        let a = t.active.id, _ = t.add(), c = t.add()
        XCTAssertEqual(t.active.id, c)
        t.remove(a)
        XCTAssertEqual(t.active.id, c)
        XCTAssertEqual(t.activeIndex, 1)
    }

    func testRemovingOnlyTabLeavesFreshEmptyTab() {
        var t = TabSet()
        let a = t.active.id
        t.update(0) { $0.tree = .leaf(UUID()) }
        t.remove(a)
        XCTAssertEqual(t.count, 1)
        XCTAssertNotEqual(t.active.id, a)
        XCTAssertNil(t.active.tree)
    }

    func testNextPreviousWrap() {
        var t = TabSet()
        let a = t.active.id, b = t.add()
        t.selectNext()
        XCTAssertEqual(t.active.id, a)
        t.selectPrevious()
        XCTAssertEqual(t.active.id, b)
        t.select(99)
        XCTAssertEqual(t.active.id, b, "out of range select is a no-op")
    }

    func testIndexContainingPane() {
        var t = TabSet()
        let p1 = UUID(), p2 = UUID()
        t.active.tree = .leaf(p1)
        t.add()
        t.active.tree = LayoutNode.leaf(p2).splitting(p2, axis: .horizontal, newPane: UUID())
        XCTAssertEqual(t.index(containing: p1), 0)
        XCTAssertEqual(t.index(containing: p2), 1)
        XCTAssertNil(t.index(containing: UUID()))
    }
}

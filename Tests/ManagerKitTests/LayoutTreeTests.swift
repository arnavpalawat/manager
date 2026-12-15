import XCTest
@testable import ManagerKit

final class LayoutTreeTests: XCTestCase {
    let a = UUID(), b = UUID(), c = UUID(), d = UUID()

    /// a | (b / c)
    var tree: LayoutNode {
        LayoutNode.leaf(a)
            .splitting(a, axis: .horizontal, newPane: b)
            .splitting(b, axis: .vertical, newPane: c)
    }

    func testSplitProducesReadingOrder() {
        XCTAssertEqual(tree.leaves, [a, b, c])
    }

    func testSplitUnknownTargetIsNoop() {
        XCTAssertEqual(tree.splitting(d, axis: .horizontal, newPane: UUID()), tree)
    }

    func testFrames() {
        let f = tree.frames(in: Rect(x: 0, y: 0, width: 100, height: 100))
        XCTAssertEqual(f[a], Rect(x: 0, y: 0, width: 50, height: 100))
        XCTAssertEqual(f[b], Rect(x: 50, y: 0, width: 50, height: 50))
        XCTAssertEqual(f[c], Rect(x: 50, y: 50, width: 50, height: 50))
    }

    func testRemoveCollapsesParent() {
        let t = tree.removing(b)
        XCTAssertEqual(t, .split(axis: .horizontal, ratio: 0.5, first: .leaf(a), second: .leaf(c)))
    }

    func testRemoveLastPaneEmptiesTree() {
        XCTAssertNil(LayoutNode.leaf(a).removing(a))
    }

    func testSwap() {
        XCTAssertEqual(tree.swapping(a, c).leaves, [c, b, a])
    }

    func testNeighbors() {
        // b and c tie on overlap and centre distance; reading order breaks the tie.
        XCTAssertEqual(tree.neighbor(of: a, .right), b)
        XCTAssertEqual(tree.neighbor(of: b, .left), a)
        XCTAssertEqual(tree.neighbor(of: c, .left), a)
        XCTAssertEqual(tree.neighbor(of: b, .down), c)
        XCTAssertEqual(tree.neighbor(of: c, .up), b)
        XCTAssertNil(tree.neighbor(of: a, .left))
        XCTAssertNil(tree.neighbor(of: b, .up))
    }

    func testNeighborPrefersLargestOverlap() {
        // a above (b | c) where b is wider than c.
        let t = LayoutNode.split(axis: .vertical, ratio: 0.5,
                                 first: .leaf(a),
                                 second: .split(axis: .horizontal, ratio: 0.7, first: .leaf(b), second: .leaf(c)))
        XCTAssertEqual(t.neighbor(of: a, .down), b)
    }

    func testSettingRatioClampsAndTargetsPath() {
        let t = tree.settingRatio(0.99, at: [true])
        guard case .split(_, let r0, _, let second) = t,
              case .split(_, let r1, _, _) = second else { return XCTFail() }
        XCTAssertEqual(r0, 0.5)
        XCTAssertEqual(r1, 1 - LayoutNode.minRatio, accuracy: 1e-12)
    }

    func testCodableRoundTrip() throws {
        let data = try JSONEncoder().encode(tree)
        XCTAssertEqual(try JSONDecoder().decode(LayoutNode.self, from: data), tree)
    }
}

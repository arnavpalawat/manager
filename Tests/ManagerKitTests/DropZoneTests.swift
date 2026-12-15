import XCTest
@testable import ManagerKit

final class DropGeometryTests: XCTestCase {
    let r = Rect(x: 0, y: 0, width: 100, height: 100)

    func testCenterAndEdges() {
        XCTAssertEqual(DropGeometry.zone(at: Point(x: 50, y: 50), in: r), .center)
        XCTAssertEqual(DropGeometry.zone(at: Point(x: 5, y: 50), in: r), .edge(.left))
        XCTAssertEqual(DropGeometry.zone(at: Point(x: 95, y: 50), in: r), .edge(.right))
        XCTAssertEqual(DropGeometry.zone(at: Point(x: 50, y: 5), in: r), .edge(.up))
        XCTAssertEqual(DropGeometry.zone(at: Point(x: 50, y: 95), in: r), .edge(.down))
    }

    func testBandBoundaryIsExclusiveAndTiesAreDeterministic() {
        XCTAssertEqual(DropGeometry.zone(at: Point(x: 25, y: 50), in: r), .center)
        XCTAssertEqual(DropGeometry.zone(at: Point(x: 24.9, y: 50), in: r), .edge(.left))
        XCTAssertEqual(DropGeometry.zone(at: Point(x: 5, y: 5), in: r), .edge(.left), "corner tie → left")
        XCTAssertEqual(DropGeometry.zone(at: Point(x: 95, y: 95), in: r), .edge(.right), "corner tie → right before down")
    }

    func testZeroSizeRectIsCenter() {
        XCTAssertEqual(DropGeometry.zone(at: Point(x: 0, y: 0), in: Rect(x: 0, y: 0, width: 0, height: 10)), .center)
    }

    func testTargetRootBandsPanesAndOutside() {
        let a = UUID(), b = UUID(), c = UUID()
        let t = LayoutNode.leaf(a).splitting(a, axis: .horizontal, newPane: b).splitting(b, axis: .vertical, newPane: c)
        let bounds = Rect(x: 0, y: 0, width: 400, height: 200)
        XCTAssertEqual(DropGeometry.target(at: Point(x: 2, y: 100), tree: t, bounds: bounds), .root(.left))
        XCTAssertEqual(DropGeometry.target(at: Point(x: 398, y: 100), tree: t, bounds: bounds), .root(.right))
        XCTAssertEqual(DropGeometry.target(at: Point(x: 100, y: 2), tree: t, bounds: bounds), .root(.up))
        XCTAssertEqual(DropGeometry.target(at: Point(x: 100, y: 198), tree: t, bounds: bounds), .root(.down))
        XCTAssertEqual(DropGeometry.target(at: Point(x: 300, y: 50), tree: t, bounds: bounds), .pane(b, .center))
        XCTAssertEqual(DropGeometry.target(at: Point(x: 210, y: 150), tree: t, bounds: bounds), .pane(c, .edge(.left)))
        XCTAssertEqual(DropGeometry.target(at: Point(x: 100, y: 100), tree: t, bounds: bounds), .pane(a, .center))
        XCTAssertNil(DropGeometry.target(at: Point(x: -1, y: 100), tree: t, bounds: bounds))
        XCTAssertNil(DropGeometry.target(at: Point(x: 100, y: 201), tree: t, bounds: bounds))
    }
}

final class LayoutMoveTests: XCTestCase {
    let a = UUID(), b = UUID(), c = UUID(), x = UUID()

    /// a | (b / c)
    var tree: LayoutNode {
        LayoutNode.leaf(a).splitting(a, axis: .horizontal, newPane: b).splitting(b, axis: .vertical, newPane: c)
    }

    func testSplittingBeforePutsNewPaneFirst() {
        XCTAssertEqual(LayoutNode.leaf(a).splitting(a, axis: .horizontal, newPane: b, before: true).leaves, [b, a])
        XCTAssertEqual(LayoutNode.leaf(a).splitting(a, axis: .vertical, newPane: b).leaves, [a, b])
    }

    func testInsertingMapsSidesToAxisAndOrder() {
        let l = LayoutNode.leaf(a)
        XCTAssertEqual(l.inserting(b, beside: a, side: .left), .split(axis: .horizontal, ratio: 0.5, first: .leaf(b), second: .leaf(a)))
        XCTAssertEqual(l.inserting(b, beside: a, side: .right), .split(axis: .horizontal, ratio: 0.5, first: .leaf(a), second: .leaf(b)))
        XCTAssertEqual(l.inserting(b, beside: a, side: .up), .split(axis: .vertical, ratio: 0.5, first: .leaf(b), second: .leaf(a)))
        XCTAssertEqual(l.inserting(b, beside: a, side: .down), .split(axis: .vertical, ratio: 0.5, first: .leaf(a), second: .leaf(b)))
    }

    func testUnknownOrSelfTargetsAreNoops() {
        XCTAssertEqual(tree.moving(x, to: .pane(a, .center)), tree)
        XCTAssertEqual(tree.moving(a, to: .pane(x, .center)), tree)
        XCTAssertEqual(tree.moving(a, to: .pane(a, .edge(.left))), tree)
    }

    func testCenterSwapsAndKeepsRatios() {
        let t = tree.settingRatio(0.7, at: [])
        let m = t.moving(a, to: .pane(c, .center))
        XCTAssertEqual(m.leaves, [c, b, a])
        XCTAssertEqual(m, t.swapping(a, c))
    }

    func testEdgeMoveCollapsesOldParent() {
        // a → below c: old root collapses, c splits in half.
        XCTAssertEqual(tree.moving(a, to: .pane(c, .edge(.down))),
                       .split(axis: .vertical, ratio: 0.5, first: .leaf(b),
                              second: .split(axis: .vertical, ratio: 0.5, first: .leaf(c), second: .leaf(a))))
        // c → right of b.
        XCTAssertEqual(tree.moving(c, to: .pane(b, .edge(.right))).leaves, [a, b, c])
        XCTAssertEqual(tree.moving(c, to: .pane(b, .edge(.right))),
                       .split(axis: .horizontal, ratio: 0.5, first: .leaf(a),
                              second: .split(axis: .horizontal, ratio: 0.5, first: .leaf(b), second: .leaf(c))))
    }

    func testSiblingReorderAndSiblingNoopKeepsRatio() {
        let pair = LayoutNode.leaf(a).splitting(a, axis: .horizontal, newPane: b).settingRatio(0.7, at: [])
        XCTAssertEqual(pair.moving(b, to: .pane(a, .edge(.left))).leaves, [b, a])
        XCTAssertEqual(pair.moving(b, to: .pane(a, .edge(.right))), pair, "already there: ratio 0.7 kept")
    }

    func testRootDocking() {
        XCTAssertEqual(tree.moving(a, to: .root(.left)), tree, "a already spans the left side")
        XCTAssertEqual(tree.moving(a, to: .root(.right)),
                       .split(axis: .horizontal, ratio: 1 - 1.0 / 3,
                              first: .split(axis: .vertical, ratio: 0.5, first: .leaf(b), second: .leaf(c)),
                              second: .leaf(a)))
        let pair = LayoutNode.leaf(a).splitting(a, axis: .horizontal, newPane: b)
        XCTAssertEqual(pair.moving(a, to: .root(.down)),
                       .split(axis: .vertical, ratio: 0.5, first: .leaf(b), second: .leaf(a)))
    }

    func testSingleLeafNeverChanges() {
        let one = LayoutNode.leaf(a)
        for target: DropTarget in [.root(.left), .root(.down), .pane(a, .center), .pane(a, .edge(.up))] {
            XCTAssertEqual(one.moving(a, to: target), one)
        }
    }

    func testPlacingNewPane() {
        XCTAssertEqual(tree.placing(x, at: .root(.left)).leaves, [x, a, b, c])
        XCTAssertEqual(tree.placing(x, at: .pane(b, .edge(.up))).leaves, [a, x, b, c])
        XCTAssertEqual(tree.placing(x, at: .pane(b, .center)), tree)
        XCTAssertEqual(tree.placing(a, at: .root(.left)), tree, "already in the tree")
    }

    // MARK: Property test

    /// Deterministic generator (SplitMix64) so failures reproduce.
    struct RNG {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func int(_ n: Int) -> Int { Int(next() % UInt64(n)) }
        mutating func unit() -> Double { Double(next() % 10_000) / 10_000 }
    }

    func testRandomMovesPreserveTilingAndLandOnTheRequestedSide() {
        var rng = RNG(state: 42)
        let eps = 1e-9
        let unitRect = Rect(x: 0, y: 0, width: 1, height: 1)
        let dirs: [Direction] = [.left, .right, .up, .down]
        for _ in 0..<200 {
            var ids = [UUID()]
            var t = LayoutNode.leaf(ids[0])
            for _ in 0..<(1 + rng.int(7)) {
                let target = ids[rng.int(ids.count)], n = UUID()
                t = t.splitting(target, axis: rng.int(2) == 0 ? .horizontal : .vertical, newPane: n, before: rng.int(2) == 0)
                ids.append(n)
            }
            // Random ratios at random paths.
            for _ in 0..<3 {
                var path: [Bool] = []
                for _ in 0..<rng.int(3) { path.append(rng.int(2) == 0) }
                t = t.settingRatio(0.2 + 0.6 * rng.unit(), at: path)
            }
            let pane = ids[rng.int(ids.count)]
            let target: DropTarget = rng.int(3) == 0
                ? .root(dirs[rng.int(4)])
                : .pane(ids[rng.int(ids.count)], rng.int(3) == 0 ? .center : .edge(dirs[rng.int(4)]))
            let before = t.frames(in: unitRect)
            let m = t.moving(pane, to: target)
            let f = m.frames(in: unitRect)

            XCTAssertEqual(Set(m.leaves), Set(t.leaves))
            XCTAssertEqual(f.values.reduce(0) { $0 + $1.width * $1.height }, 1, accuracy: 1e-6)

            guard let p = f[pane] else { return XCTFail("pane lost") }
            switch target {
            case .pane(let tid, .center) where tid != pane:
                XCTAssertEqual(p, before[tid], "swap takes the target's exact frame")
            case .pane(let tid, .edge(let side)) where tid != pane:
                let q = f[tid]!
                switch side {
                case .left: XCTAssertTrue(abs(p.maxX - q.x) < eps && abs(p.y - q.y) < eps && abs(p.height - q.height) < eps)
                case .right: XCTAssertTrue(abs(q.maxX - p.x) < eps && abs(p.y - q.y) < eps && abs(p.height - q.height) < eps)
                case .up: XCTAssertTrue(abs(p.maxY - q.y) < eps && abs(p.x - q.x) < eps && abs(p.width - q.width) < eps)
                case .down: XCTAssertTrue(abs(q.maxY - p.y) < eps && abs(p.x - q.x) < eps && abs(p.width - q.width) < eps)
                }
            case .root(let side) where t.leaves.count >= 2:
                switch side {
                case .left: XCTAssertTrue(p.x < eps && abs(p.height - 1) < eps)
                case .right: XCTAssertTrue(abs(p.maxX - 1) < eps && abs(p.height - 1) < eps)
                case .up: XCTAssertTrue(p.y < eps && abs(p.width - 1) < eps)
                case .down: XCTAssertTrue(abs(p.maxY - 1) < eps && abs(p.width - 1) < eps)
                }
            default:
                XCTAssertEqual(m, t, "self / single-leaf targets are no-ops")
            }
        }
    }
}

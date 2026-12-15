import Foundation

public struct Point: Equatable, Sendable {
    public var x, y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}

/// Where inside a tile a dragged tile is dropped.
public enum DropZone: Equatable, Sendable {
    /// Swap the two tiles.
    case center
    /// Split the target and put the dragged tile on this side of it.
    case edge(Direction)
}

public enum DropTarget: Equatable, Sendable {
    case pane(PaneID, DropZone)
    /// Dock along the container's edge, full height (left/right) or full width (up/down).
    case root(Direction)
}

/// VS Code–style drop classification. Coordinates: origin top-left, y down (same as `Rect`).
public enum DropGeometry {
    /// Edge bands are this fraction of the tile's width/height; the rest is the swap zone.
    public static let edgeFraction = 0.25
    /// Points from the container edge that dock at the root instead of targeting the tile there.
    public static let rootBand = 12.0

    /// Ties between equally close edges resolve left, right, up, down.
    public static func zone(at p: Point, in r: Rect, edgeFraction: Double = edgeFraction) -> DropZone {
        guard r.width > 0, r.height > 0 else { return .center }
        let distances: [(Direction, Double)] = [
            (.left, (p.x - r.x) / r.width), (.right, (r.maxX - p.x) / r.width),
            (.up, (p.y - r.y) / r.height), (.down, (r.maxY - p.y) / r.height),
        ]
        var best = distances[0]
        for d in distances.dropFirst() where d.1 < best.1 { best = d }
        return best.1 < edgeFraction ? .edge(best.0) : .center
    }

    /// nil when `p` is outside `bounds`.
    public static func target(at p: Point, tree: LayoutNode, bounds: Rect,
                              rootBand: Double = rootBand, edgeFraction: Double = edgeFraction) -> DropTarget? {
        guard p.x >= bounds.x, p.x <= bounds.maxX, p.y >= bounds.y, p.y <= bounds.maxY else { return nil }
        let edges: [(Direction, Double)] = [
            (.left, p.x - bounds.x), (.right, bounds.maxX - p.x), (.up, p.y - bounds.y), (.down, bounds.maxY - p.y),
        ]
        var nearest = edges[0]
        for e in edges.dropFirst() where e.1 < nearest.1 { nearest = e }
        if nearest.1 < rootBand { return .root(nearest.0) }

        let frames = tree.frames(in: bounds)
        for id in tree.leaves {
            guard let f = frames[id], p.x >= f.x, p.x <= f.maxX, p.y >= f.y, p.y <= f.maxY else { continue }
            return .pane(id, zone(at: p, in: f, edgeFraction: edgeFraction))
        }
        return nil
    }
}

extension LayoutNode {
    /// Put `newPane` on `side` of `target`, splitting the target in half.
    public func inserting(_ newPane: PaneID, beside target: PaneID, side: Direction) -> LayoutNode {
        switch side {
        case .left: return splitting(target, axis: .horizontal, newPane: newPane, before: true)
        case .right: return splitting(target, axis: .horizontal, newPane: newPane)
        case .up: return splitting(target, axis: .vertical, newPane: newPane, before: true)
        case .down: return splitting(target, axis: .vertical, newPane: newPane)
        }
    }

    /// Wrap the whole tree with `pane` docked along `side`. It gets half the space next to a
    /// single tile, otherwise a third.
    func docking(_ pane: PaneID, side: Direction) -> LayoutNode {
        let f = leaves.count == 1 ? 0.5 : 1.0 / 3
        switch side {
        case .left: return .split(axis: .horizontal, ratio: f, first: .leaf(pane), second: self)
        case .right: return .split(axis: .horizontal, ratio: 1 - f, first: self, second: .leaf(pane))
        case .up: return .split(axis: .vertical, ratio: f, first: .leaf(pane), second: self)
        case .down: return .split(axis: .vertical, ratio: 1 - f, first: self, second: .leaf(pane))
        }
    }

    /// Add a pane that isn't in the tree yet at a drop target (center targets don't apply).
    public func placing(_ newPane: PaneID, at target: DropTarget) -> LayoutNode {
        guard !contains(newPane) else { return self }
        switch target {
        case .pane(let t, .edge(let side)) where contains(t): return inserting(newPane, beside: t, side: side)
        case .root(let side): return docking(newPane, side: side)
        default: return self
        }
    }

    /// Move an existing pane to a drop target. Returns `self` (ratios untouched) when the drop
    /// would not change the layout's shape, e.g. dropping a tile on the side it already occupies.
    public func moving(_ pane: PaneID, to target: DropTarget) -> LayoutNode {
        guard contains(pane), leaves.count >= 2 else { return self }
        let result: LayoutNode
        switch target {
        case .pane(let t, let zone):
            guard t != pane, contains(t) else { return self }
            switch zone {
            case .center:
                result = swapping(pane, t)
            case .edge(let side):
                guard let rest = removing(pane) else { return self }
                result = rest.inserting(pane, beside: t, side: side)
            }
        case .root(let side):
            guard let rest = removing(pane) else { return self }
            result = rest.docking(pane, side: side)
        }
        return result.sameShape(as: self) ? self : result
    }

    /// Same structure, axes and leaf placement; ratios ignored.
    func sameShape(as other: LayoutNode) -> Bool {
        switch (self, other) {
        case (.leaf(let a), .leaf(let b)): return a == b
        case (.split(let ax, _, let a1, let b1), .split(let bx, _, let a2, let b2)):
            return ax == bx && a1.sameShape(as: a2) && b1.sameShape(as: b2)
        default: return false
        }
    }
}
